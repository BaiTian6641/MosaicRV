// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 Phase 4A -- Exhaustive Unit Testbench
// (`sim/tb/w4_v31/tb_w4_v31_p4a_be_blocks.cpp`)
// ============================================================================
// Verifies all 3 standalone Phase 4A Superset Backend blocks against
// independent C++ reference models + kills all 6 negative-control mutants:
//   1. `mosaic_dual_flags_rename`:
//        - Directed partial-flag tests (`INC/DEC` SPAZO-only, `CLC/STC` CF-only,
//          full ADD/SUB, 0-bubble WB wakeup & 4-port bypass, 4-slot checkpoints
//          + mid-bundle save + restore across older commits, flush, CSR R/W)
//        - 50,000-cycle randomized ROB lockstep stress test with continuous
//          freelist conservation checking
//        - Kills MOSAIC_DFLAG_MUTANT_CF_CLOBBER & MOSAIC_DFLAG_MUTANT_TAG_LEAK
//   2. `mosaic_alu`:
//        - `zext32_i`, `cmov_en_i/cond/alt`, `tag_guard_en/mask/exp/fail`,
//          `EXT_TAG_GUARD_EQ`, exact 8b/16b/32b/64b `{CF, SF, PF, AF, ZF, OF}`
//          across ADD/SUB/ADDW/SUBW/EXT_ADD_CARRY/EXT_SUB_BORROW/AND/OR/XOR/
//          SHL/SHR/SRA + 20,000 randomized vectors + legacy RV64 spot checks
//        - Kills MOSAIC_ALU_MUTANT_ZEXT32_SEXT & MOSAIC_ALU_MUTANT_TAG_GUARD_PASS
//   3. `mosaic_csa_agu`:
//        - 4-operand `seg_base + rs1 + (rs2 << scale) + disp_sext`, RV64
//          `sh{1,2,3}add + ld`, `addr32_mask_i`, 66-bit unsigned I08 wrap-attack
//          bounds guard (`0xFFFF_FFFF_FFFF_FFF8 + 8/16`, exact limit boundaries,
//          `access_bytes == 0`), Pointer Masking (`PMLEN = 0/7/8/16`, paged vs
//          bare) + 10,000 randomized vectors against 128-bit oracle
//        - Kills MOSAIC_AGU_MUTANT_I08_WRAP64 & MOSAIC_AGU_MUTANT_SCALE_DROP
// ============================================================================

#include "Vw4_v31_p4a_be_blocks_tb.h"
#include "verilated.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <random>
#include <vector>

namespace {

static uint64_t g_checks = 0;
static uint64_t g_failures = 0;

#define CHECK(cond, fmt, ...)                                                  \
    do {                                                                       \
        ++g_checks;                                                            \
        if (!(cond)) {                                                         \
            ++g_failures;                                                      \
            std::fprintf(stderr, "FAIL [%s:%d]: " fmt "\n", __FILE__,          \
                         __LINE__, ##__VA_ARGS__);                             \
            if (g_failures >= 16) {                                            \
                std::fprintf(stderr, "Aborting after 16 failures.\n");         \
                return false;                                                  \
            }                                                                  \
        }                                                                      \
    } while (0)

static inline int popcnt16(uint16_t x) {
    return __builtin_popcount(static_cast<unsigned>(x));
}

static inline uint8_t even_parity8(uint8_t v) {
    return static_cast<uint8_t>((__builtin_parity(static_cast<unsigned>(v)) ^ 1) & 1);
}

// ----------------------------------------------------------------------------
// Part 1: Dual Flags Rename (`mosaic_dual_flags_rename`) Reference & Tests
// ----------------------------------------------------------------------------
struct RobEntry {
    uint64_t seq = 0;
    bool wr_cf = false;
    uint8_t cf_tag = 0;
    bool cf_wb_done = false;
    uint8_t cf_val = 0;

    bool wr_spazo = false;
    uint8_t spazo_tag = 0;
    bool spazo_wb_done = false;
    uint8_t spazo_val = 0;

    bool has_ckpt = false;
    uint8_t ckpt_id = 0;
};

struct CkptRef {
    bool valid = false;
    uint64_t branch_seq = 0;
    uint8_t cf_spec_tag = 0;
    uint8_t spazo_spec_tag = 0;
    uint16_t cf_ymask = 0;
    uint16_t spazo_ymask = 0;
    uint8_t yckpts = 0;
};

struct DualFlagsModel {
    std::array<uint8_t, 16> cf_val{};
    std::array<bool, 16> cf_rdy{};
    uint16_t cf_free = 0;
    uint16_t cf_inf = 0;
    uint8_t cmt_cf_tag = 0;
    uint8_t spec_cf_tag = 0;
    uint8_t cmt_cf_val = 0;

    std::array<uint8_t, 16> sp_val{};
    std::array<bool, 16> sp_rdy{};
    uint16_t sp_free = 0;
    uint16_t sp_inf = 0;
    uint8_t cmt_sp_tag = 0;
    uint8_t spec_sp_tag = 0;
    uint8_t cmt_sp_val = 0;

    std::array<CkptRef, 4> ckpts{};
    std::deque<RobEntry> rob;
    uint64_t next_seq = 1;

    void reset() {
        cf_val.fill(0);
        cf_rdy.fill(false);
        cf_rdy[0] = true;
        cf_free = 0xFFFEu;
        cf_inf = 0;
        cmt_cf_tag = 0;
        spec_cf_tag = 0;
        cmt_cf_val = 0;

        sp_val.fill(0);
        sp_rdy.fill(false);
        sp_rdy[0] = true;
        sp_free = 0xFFFEu;
        sp_inf = 0;
        cmt_sp_tag = 0;
        spec_sp_tag = 0;
        cmt_sp_val = 0;

        for (auto& c : ckpts) c = CkptRef{};
        rob.clear();
        next_seq = 1;
    }

    int free_ckpt_slot() const {
        for (int i = 0; i < 4; ++i) {
            if (!ckpts[i].valid) return i;
        }
        return -1;
    }
};

static void clear_df_inputs(Vw4_v31_p4a_be_blocks_tb& dut) {
    dut.df_alloc_valid_i = 0;
    dut.df_alloc_wr_cf_i = 0;
    dut.df_alloc_wr_spazo_i = 0;
    dut.df_alloc_rd_cf_i = 0;
    dut.df_alloc_rd_spazo_i = 0;
    dut.df_wb_cf_valid_i = 0;
    dut.df_wb_cf_tag_i = 0;
    dut.df_wb_cf_val_i = 0;
    dut.df_wb_spazo_valid_i = 0;
    dut.df_wb_spazo_tag_i = 0;
    dut.df_wb_spazo_val_i = 0;
    dut.df_rd_cf_tag_i = 0;
    dut.df_rd_spazo_tag_i = 0;
    dut.df_ckpt_save_i = 0;
    dut.df_ckpt_save_id_i = 0;
    dut.df_ckpt_save_at_lane_en_i = 0;
    dut.df_ckpt_save_lane_i = 0;
    dut.df_ckpt_restore_i = 0;
    dut.df_ckpt_restore_id_i = 0;
    dut.df_ckpt_release_mask_i = 0;
    dut.df_commit_valid_i = 0;
    dut.df_commit_wr_cf_i = 0;
    dut.df_commit_cf_tag_i = 0;
    dut.df_commit_wr_spazo_i = 0;
    dut.df_commit_spazo_tag_i = 0;
    dut.df_flush_i = 0;
    dut.df_csr_flags_we_i = 0;
    dut.df_csr_cf_wdata_i = 0;
    dut.df_csr_spazo_wdata_i = 0;
}

static void tick(Vw4_v31_p4a_be_blocks_tb& dut) {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
}

static bool check_df_conservation(const Vw4_v31_p4a_be_blocks_tb& dut, const char* ctx) {
    uint16_t cf_free = dut.df_cf_free_mask_o;
    uint16_t cf_inf = dut.df_cf_in_flight_mask_o;
    uint16_t cf_cmt = static_cast<uint16_t>(1u << dut.df_cmt_cf_tag_o);
    uint16_t sp_free = dut.df_spazo_free_mask_o;
    uint16_t sp_inf = dut.df_spazo_in_flight_mask_o;
    uint16_t sp_cmt = static_cast<uint16_t>(1u << dut.df_cmt_spazo_tag_o);

    CHECK((cf_free & cf_inf) == 0, "%s: CF free & in_flight overlap (0x%04x & 0x%04x)", ctx, cf_free, cf_inf);
    CHECK((cf_free & cf_cmt) == 0, "%s: CF cmt tag %u in free mask 0x%04x", ctx, dut.df_cmt_cf_tag_o, cf_free);
    CHECK((cf_inf & cf_cmt) == 0, "%s: CF cmt tag %u in in_flight mask 0x%04x", ctx, dut.df_cmt_cf_tag_o, cf_inf);
    CHECK((cf_free | cf_inf | cf_cmt) == 0xFFFFu, "%s: CF tag leak! union=0x%04x", ctx, (cf_free | cf_inf | cf_cmt));
    CHECK(popcnt16(cf_free) + popcnt16(cf_inf) + 1 == 16, "%s: CF popcount conservation violated (%d+%d+1 != 16)",
          ctx, popcnt16(cf_free), popcnt16(cf_inf));
    CHECK(dut.df_cf_free_count_o == popcnt16(cf_free), "%s: CF free_count mismatch", ctx);
    CHECK(((cf_inf | cf_cmt) & (1u << dut.df_spec_cf_tag_o)) != 0, "%s: CF spec tag %u not live", ctx, dut.df_spec_cf_tag_o);

    CHECK((sp_free & sp_inf) == 0, "%s: SPAZO free & in_flight overlap", ctx);
    CHECK((sp_free & sp_cmt) == 0, "%s: SPAZO cmt tag in free mask", ctx);
    CHECK((sp_inf & sp_cmt) == 0, "%s: SPAZO cmt tag in in_flight mask", ctx);
    CHECK((sp_free | sp_inf | sp_cmt) == 0xFFFFu, "%s: SPAZO tag leak! union=0x%04x", ctx, (sp_free | sp_inf | sp_cmt));
    CHECK(popcnt16(sp_free) + popcnt16(sp_inf) + 1 == 16, "%s: SPAZO popcount conservation violated", ctx);
    CHECK(dut.df_spazo_free_count_o == popcnt16(sp_free), "%s: SPAZO free_count mismatch", ctx);
    CHECK(((sp_inf | sp_cmt) & (1u << dut.df_spec_spazo_tag_o)) != 0, "%s: SPAZO spec tag %u not live", ctx, dut.df_spec_spazo_tag_o);
    return true;
}

static bool run_dual_flags_tests(Vw4_v31_p4a_be_blocks_tb& dut) {
    std::printf("[1/3] Testing mosaic_dual_flags_rename (directed + 50,000-cycle random stress)...\n");

    // Reset
    clear_df_inputs(dut);
    dut.rst_n_i = 0;
    tick(dut);
    tick(dut);
    dut.rst_n_i = 1;
    dut.eval();
    if (!check_df_conservation(dut, "reset")) return false;
    CHECK(dut.df_cmt_cf_tag_o == 0 && dut.df_spec_cf_tag_o == 0, "reset CF tags != 0");
    CHECK(dut.df_cmt_spazo_tag_o == 0 && dut.df_spec_spazo_tag_o == 0, "reset SPAZO tags != 0");
    CHECK(dut.df_cf_ready_mask_o == 0x0001u, "reset CF ready mask != 1");
    CHECK(dut.df_spazo_ready_mask_o == 0x0001u, "reset SPAZO ready mask != 1");

    // Directed Test A: Write CSR arch flags CF=1, SPAZO=5'b10101
    dut.df_csr_flags_we_i = 1;
    dut.df_csr_cf_wdata_i = 1;
    dut.df_csr_spazo_wdata_i = 0x15;
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    CHECK(dut.df_csr_cf_rdata_o == 1 && dut.df_csr_spazo_rdata_o == 0x15, "CSR R/W mismatch");

    // Directed Test B: INC/DEC (SPAZO-only write in lane 0) + ADC (CF reader in lane 1)
    // in the SAME 4-wide bundle -> lane 1 MUST see OLD CF tag 0 READY with val=1 (zero false CF stall!)
    // AND spec_cf_tag MUST remain 0! (Kills MOSAIC_DFLAG_MUTANT_CF_CLOBBER)
    dut.df_alloc_valid_i = 0b0011;
    dut.df_alloc_wr_cf_i = 0b0000;
    dut.df_alloc_wr_spazo_i = 0b0001;  // lane 0: INC/DEC
    dut.df_alloc_rd_cf_i = 0b0010;     // lane 1: reads CF
    dut.df_alloc_rd_spazo_i = 0b0010;  // lane 1: also reads SPAZO (must depend on lane 0!)
    dut.eval();

    CHECK(dut.df_alloc_ready_o == 1, "INC+ADC bundle not ready");
    CHECK(dut.df_alloc_cf_wr_valid_o == 0, "INC/DEC must NOT allocate CF tag (wr_valid=0x%x)", dut.df_alloc_cf_wr_valid_o);
    CHECK(dut.df_alloc_spazo_wr_valid_o == 0b0001, "INC/DEC must allocate SPAZO tag in lane 0");
    uint8_t inc_spazo_tag = static_cast<uint8_t>(dut.df_alloc_spazo_wr_tag_o & 0xFu);
    uint8_t adc_cf_rd_tag = static_cast<uint8_t>((dut.df_alloc_cf_rd_tag_o >> 4) & 0xFu);
    uint8_t adc_sp_rd_tag = static_cast<uint8_t>((dut.df_alloc_spazo_rd_tag_o >> 4) & 0xFu);
    CHECK(adc_cf_rd_tag == 0, "lane 1 CF reader got tag %u instead of untouched tag 0", adc_cf_rd_tag);
    CHECK(((dut.df_alloc_cf_rd_ready_o >> 1) & 1u) == 1, "lane 1 CF reader falsely stalled by INC/DEC!");
    CHECK(((dut.df_alloc_cf_rd_val_o >> 1) & 1u) == 1, "lane 1 CF reader lost CF=1 value!");
    CHECK(adc_sp_rd_tag == inc_spazo_tag, "lane 1 SPAZO reader did not forward lane 0 INC tag");
    CHECK(((dut.df_alloc_spazo_rd_ready_o >> 1) & 1u) == 0, "lane 1 SPAZO reader falsely ready on new INC tag");

    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    if (!check_df_conservation(dut, "after_inc")) return false;
    CHECK(dut.df_spec_cf_tag_o == 0, "INC/DEC clobbered spec_cf_tag_o to %u!", dut.df_spec_cf_tag_o);
    CHECK(dut.df_cf_free_count_o == 15, "INC/DEC consumed a CF free tag! free=%u", dut.df_cf_free_count_o);
    CHECK(dut.df_spec_spazo_tag_o == inc_spazo_tag, "INC/DEC did not update spec_spazo_tag_o");
    CHECK(dut.df_spazo_free_count_o == 14, "INC/DEC did not consume exactly 1 SPAZO tag");

    // Directed Test C: 0-bubble same-cycle WB wakeup & 4-port bypass on inc_spazo_tag
    dut.df_wb_spazo_valid_i = 0b0010;  // WB lane 1
    dut.df_wb_spazo_tag_i = static_cast<uint16_t>(inc_spazo_tag) << 4;
    dut.df_wb_spazo_val_i = static_cast<uint32_t>(0x1Au) << 5;
    dut.df_rd_spazo_tag_i = static_cast<uint16_t>(inc_spazo_tag) << 8;  // read port 2
    dut.df_alloc_valid_i = 0b0001;
    dut.df_alloc_rd_spazo_i = 0b0001;
    dut.eval();
    CHECK(((dut.df_spazo_ready_mask_o >> inc_spazo_tag) & 1u) == 1, "0-bubble spazo_ready_mask_o missed WB!");
    CHECK(dut.df_wb_spazo_wake_valid_o == 0b0010, "wb_spazo_wake_valid_o mismatch");
    CHECK(((dut.df_wb_spazo_wake_tag_o >> 4) & 0xFu) == inc_spazo_tag, "wb_spazo_wake_tag_o mismatch");
    CHECK(((dut.df_rd_spazo_ready_o >> 2) & 1u) == 1, "rd port 2 missed same-cycle WB bypass ready");
    CHECK(((dut.df_rd_spazo_val_o >> 10) & 0x1Fu) == 0x1Au, "rd port 2 missed same-cycle WB bypass val");
    CHECK((dut.df_alloc_spazo_rd_ready_o & 1u) == 1, "alloc rd missed same-cycle WB bypass");
    CHECK((dut.df_alloc_spazo_rd_val_o & 0x1Fu) == 0x1Au, "alloc rd val missed same-cycle WB bypass");
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();

    // Directed Test D: CLC (CF-only write) + branch checkpoint + younger full writes + mispredict rollback
    // (Kills MOSAIC_DFLAG_MUTANT_TAG_LEAK)
    dut.df_alloc_valid_i = 0b0111;       // lane 0: CLC, lane 1: branch (save ckpt 0 at lane 1), lane 2: ADD (CF+SPAZO)
    dut.df_alloc_wr_cf_i = 0b0101;       // lanes 0 and 2 write CF
    dut.df_alloc_wr_spazo_i = 0b0100;    // lane 2 writes SPAZO
    dut.df_alloc_rd_spazo_i = 0b0010;    // lane 1 reads SPAZO (must still see ready inc_spazo_tag!)
    dut.df_ckpt_save_i = 1;
    dut.df_ckpt_save_id_i = 0;
    dut.df_ckpt_save_at_lane_en_i = 1;
    dut.df_ckpt_save_lane_i = 1;
    dut.eval();
    CHECK(dut.df_alloc_ready_o == 1, "CLC+BR+ADD bundle not ready");
    CHECK(((dut.df_alloc_spazo_rd_ready_o >> 1) & 1u) == 1, "CLC falsely stalled lane 1 SPAZO reader!");
    uint8_t clc_cf_tag = static_cast<uint8_t>(dut.df_alloc_cf_wr_tag_o & 0xFu);
    uint8_t add_cf_tag = static_cast<uint8_t>((dut.df_alloc_cf_wr_tag_o >> 8) & 0xFu);
    uint8_t add_sp_tag = static_cast<uint8_t>((dut.df_alloc_spazo_wr_tag_o >> 8) & 0xFu);
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    if (!check_df_conservation(dut, "after_clc_br_add")) return false;
    CHECK(dut.df_spec_cf_tag_o == add_cf_tag && dut.df_spec_spazo_tag_o == add_sp_tag, "post-bundle spec tags wrong");

    // Commit older inc_spazo_tag while ckpt 0 is alive, THEN restore ckpt 0!
    dut.df_commit_valid_i = 0b01;
    dut.df_commit_wr_spazo_i = 0b01;
    dut.df_commit_spazo_tag_i = inc_spazo_tag;
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    if (!check_df_conservation(dut, "after_older_commit_with_ckpt")) return false;
    CHECK(dut.df_cmt_spazo_tag_o == inc_spazo_tag, "commit did not advance cmt_spazo_tag");

    // Restore ckpt 0: must restore spec_cf -> clc_cf_tag, spec_spazo -> inc_spazo_tag,
    // and reclaim add_cf_tag & add_sp_tag with ZERO leak!
    dut.df_ckpt_restore_i = 1;
    dut.df_ckpt_restore_id_i = 0;
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    if (!check_df_conservation(dut, "after_ckpt0_restore")) return false;
    CHECK(dut.df_spec_cf_tag_o == clc_cf_tag, "ckpt restore spec_cf mismatch (%u != %u)", dut.df_spec_cf_tag_o, clc_cf_tag);
    CHECK(dut.df_spec_spazo_tag_o == inc_spazo_tag, "ckpt restore spec_spazo mismatch");
    CHECK(((dut.df_cf_free_mask_o >> add_cf_tag) & 1u) == 1, "add_cf_tag leaked on ckpt restore!");
    CHECK(((dut.df_spazo_free_mask_o >> add_sp_tag) & 1u) == 1, "add_sp_tag leaked on ckpt restore!");

    // Flush back to committed tags
    dut.df_flush_i = 1;
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    if (!check_df_conservation(dut, "after_flush")) return false;
    CHECK(dut.df_spec_cf_tag_o == dut.df_cmt_cf_tag_o, "flush spec_cf != cmt_cf");
    CHECK(dut.df_spec_spazo_tag_o == dut.df_cmt_spazo_tag_o, "flush spec_spazo != cmt_spazo");
    CHECK(dut.df_cf_free_count_o == 15 && dut.df_spazo_free_count_o == 15, "flush did not reclaim all tags");

    // -------------------------------------------------------------------------
    // Directed P1-1 & P2-2 Regression Tests:
    //   1. ckpt_save_i on stalled alloc bundle (alloc_ready_o == 0) MUST NOT set ckpt_valid_o
    //   2. Stray/late WB targeting committed tag MUST NOT corrupt PRF or same-cycle rd_*_val_o
    // -------------------------------------------------------------------------
    dut.rst_n_i = 0;
    clear_df_inputs(dut);
    tick(dut);
    dut.rst_n_i = 1;
    dut.eval();

    // P2-2: Set committed CF=1, SPAZO=0x15 via CSR write, then fire stray WB to committed tag 0
    dut.df_csr_flags_we_i = 1;
    dut.df_csr_cf_wdata_i = 1;
    dut.df_csr_spazo_wdata_i = 0x15;
    tick(dut);
    clear_df_inputs(dut);
    dut.df_wb_cf_valid_i = 0x1;
    dut.df_wb_cf_tag_i = 0;
    dut.df_wb_cf_val_i = 0;
    dut.df_wb_spazo_valid_i = 0x1;
    dut.df_wb_spazo_tag_i = 0;
    dut.df_wb_spazo_val_i = 0x0A;
    dut.df_rd_cf_tag_i = 0;
    dut.df_rd_spazo_tag_i = 0;
    dut.eval();
    CHECK((dut.df_rd_cf_val_o & 1u) == 1u && dut.df_csr_cf_rdata_o == 1u,
          "P2-2 same-cycle stray WB corrupted rd_cf_val(cmt)");
    CHECK((dut.df_rd_spazo_val_o & 0x1Fu) == 0x15u && dut.df_csr_spazo_rdata_o == 0x15u,
          "P2-2 same-cycle stray WB corrupted rd_spazo_val(cmt)");
    CHECK(dut.df_wb_cf_wake_valid_o == 0 && dut.df_wb_spazo_wake_valid_o == 0,
          "P2-2 stray WB to committed tag should not wake IQ");
    tick(dut);
    clear_df_inputs(dut);
    dut.df_rd_cf_tag_i = 0;
    dut.df_rd_spazo_tag_i = 0;
    dut.eval();
    CHECK((dut.df_rd_cf_val_o & 1u) == 1u && dut.df_csr_cf_rdata_o == 1u,
          "P2-2 post-edge stray WB corrupted cf_prf_val_q(cmt)");
    CHECK((dut.df_rd_spazo_val_o & 0x1Fu) == 0x15u && dut.df_csr_spazo_rdata_o == 0x15u,
          "P2-2 post-edge stray WB corrupted spazo_prf_val_q(cmt)");

    // P1-1: Drain CF freelist down to 2 free tags (13 allocs), then attempt stalled 4-wide alloc + ckpt_save_i
    for (int b = 0; b < 3; ++b) {
        clear_df_inputs(dut);
        dut.df_alloc_valid_i = 0xF;
        dut.df_alloc_wr_cf_i = 0xF;
        tick(dut);
    }
    clear_df_inputs(dut);
    dut.df_alloc_valid_i = 0x1;
    dut.df_alloc_wr_cf_i = 0x1;
    tick(dut);
    clear_df_inputs(dut);
    dut.df_alloc_valid_i = 0xF;
    dut.df_alloc_wr_cf_i = 0xF;
    dut.df_ckpt_save_i = 1;
    dut.df_ckpt_save_id_i = 0;
    dut.df_ckpt_save_at_lane_en_i = 1;
    dut.df_ckpt_save_lane_i = 1;
    dut.eval();
    CHECK(dut.df_alloc_ready_o == 0 && dut.df_cf_free_count_o == 2, "P1-1 stall setup mismatch");
    tick(dut);
    clear_df_inputs(dut);
    dut.eval();
    CHECK(dut.df_ckpt_valid_o == 0, "P1-1 stalled alloc bundle MUST NOT allocate ckpt slot!");
    CHECK(dut.df_cf_free_count_o == 2, "P1-1 stalled alloc mutated free count!");
    if (!check_df_conservation(dut, "after_p1_1_stall_save")) return false;

    // -------------------------------------------------------------------------
    // 50,000-cycle randomized lockstep stress test against Golden Reference
    // -------------------------------------------------------------------------
    dut.rst_n_i = 0;
    clear_df_inputs(dut);
    tick(dut);
    dut.rst_n_i = 1;
    dut.eval();

    DualFlagsModel ref;
    ref.reset();
    std::mt19937_64 rng(0x20261220ULL);

    uint64_t stat_allocs = 0, stat_inc = 0, stat_clc = 0, stat_full = 0;
    uint64_t stat_wbs = 0, stat_commits = 0, stat_ckpts = 0, stat_restores = 0, stat_flushes = 0;

    for (int cyc = 0; cyc < 50000; ++cyc) {
        clear_df_inputs(dut);

        // 1. Randomly pick up to 4 un-written-back tags for CF and SPAZO writeback
        std::vector<size_t> pend_cf, pend_sp;
        for (size_t idx = 0; idx < ref.rob.size(); ++idx) {
            if (ref.rob[idx].wr_cf && !ref.rob[idx].cf_wb_done) pend_cf.push_back(idx);
            if (ref.rob[idx].wr_spazo && !ref.rob[idx].spazo_wb_done) pend_sp.push_back(idx);
        }

        uint8_t wb_cf_v = 0;
        uint16_t wb_cf_t = 0;
        uint8_t wb_cf_d = 0;
        std::vector<size_t> wb_cf_chosen;
        for (int w = 0; w < 4 && !pend_cf.empty(); ++w) {
            if ((rng() % 3) == 0) {
                size_t pick = rng() % pend_cf.size();
                size_t ridx = pend_cf[pick];
                pend_cf.erase(pend_cf.begin() + static_cast<long>(pick));
                wb_cf_chosen.push_back(ridx);
                uint8_t val = static_cast<uint8_t>(rng() & 1u);
                ref.rob[ridx].cf_val = val;
                wb_cf_v |= static_cast<uint8_t>(1u << w);
                wb_cf_t |= static_cast<uint16_t>(ref.rob[ridx].cf_tag) << (w * 4);
                wb_cf_d |= static_cast<uint8_t>(val << w);
                ++stat_wbs;
            }
        }

        uint8_t wb_sp_v = 0;
        uint16_t wb_sp_t = 0;
        uint32_t wb_sp_d = 0;
        std::vector<size_t> wb_sp_chosen;
        for (int w = 0; w < 4 && !pend_sp.empty(); ++w) {
            if ((rng() % 3) == 0) {
                size_t pick = rng() % pend_sp.size();
                size_t ridx = pend_sp[pick];
                pend_sp.erase(pend_sp.begin() + static_cast<long>(pick));
                wb_sp_chosen.push_back(ridx);
                uint8_t val = static_cast<uint8_t>(rng() & 0x1Fu);
                ref.rob[ridx].spazo_val = val;
                wb_sp_v |= static_cast<uint8_t>(1u << w);
                wb_sp_t |= static_cast<uint16_t>(ref.rob[ridx].spazo_tag) << (w * 4);
                wb_sp_d |= static_cast<uint32_t>(val) << (w * 5);
                ++stat_wbs;
            }
        }

        dut.df_wb_cf_valid_i = wb_cf_v;
        dut.df_wb_cf_tag_i = wb_cf_t;
        dut.df_wb_cf_val_i = wb_cf_d;
        dut.df_wb_spazo_valid_i = wb_sp_v;
        dut.df_wb_spazo_tag_i = wb_sp_t;
        dut.df_wb_spazo_val_i = wb_sp_d;

        // 2. Decide up to 2 in-order ROB commits from ROB head (if WB done or bypassing this cycle!)
        auto is_cf_ready_now = [&](size_t ridx) -> bool {
            if (!ref.rob[ridx].wr_cf) return true;
            if (ref.rob[ridx].cf_wb_done) return true;
            for (size_t x : wb_cf_chosen) if (x == ridx) return true;
            return false;
        };
        auto is_sp_ready_now = [&](size_t ridx) -> bool {
            if (!ref.rob[ridx].wr_spazo) return true;
            if (ref.rob[ridx].spazo_wb_done) return true;
            for (size_t x : wb_sp_chosen) if (x == ridx) return true;
            return false;
        };

        // First decide flush / branch restore / checkpoint release
        bool do_flush = ((rng() % 200) == 0);
        bool do_restore = false;
        uint8_t restore_id = 0;
        uint8_t release_mask = 0;

        if (!do_flush && ((rng() % 25) == 0)) {
            std::vector<int> active_ck;
            for (int c = 0; c < 4; ++c) if (ref.ckpts[c].valid) active_ck.push_back(c);
            if (!active_ck.empty()) {
                do_restore = true;
                restore_id = static_cast<uint8_t>(active_ck[rng() % active_ck.size()]);
            }
        }

        // Determine how many oldest ROB entries can commit (NEVER commit past an active unresolved branch!)
        int cmt_cnt = 0;
        uint8_t cmt_v = 0, cmt_wcf = 0, cmt_wsp = 0;
        uint8_t cmt_cft = 0, cmt_spt = 0;
        for (int r = 0; r < 2 && r < static_cast<int>(ref.rob.size()); ++r) {
            const auto& e = ref.rob[r];
            // If this ROB entry owns the checkpoint being restored this cycle, don't commit past it
            if (do_restore && e.has_ckpt && e.ckpt_id == restore_id) break;
            if (!is_cf_ready_now(r) || !is_sp_ready_now(r)) break;
            // If entry is a branch checkpoint, releasing it as correctly predicted commits it
            if (e.has_ckpt) {
                if (do_restore) break; // keep restore semantics clean
                release_mask |= static_cast<uint8_t>(1u << e.ckpt_id);
            }
            cmt_v |= static_cast<uint8_t>(1u << r);
            if (e.wr_cf) {
                cmt_wcf |= static_cast<uint8_t>(1u << r);
                cmt_cft |= static_cast<uint8_t>(e.cf_tag << (r * 4));
            }
            if (e.wr_spazo) {
                cmt_wsp |= static_cast<uint8_t>(1u << r);
                cmt_spt |= static_cast<uint8_t>(e.spazo_tag << (r * 4));
            }
            ++cmt_cnt;
            ++stat_commits;
        }

        dut.df_commit_valid_i = cmt_v;
        dut.df_commit_wr_cf_i = cmt_wcf;
        dut.df_commit_cf_tag_i = cmt_cft;
        dut.df_commit_wr_spazo_i = cmt_wsp;
        dut.df_commit_spazo_tag_i = cmt_spt;
        dut.df_ckpt_release_mask_i = release_mask;
        dut.df_flush_i = do_flush ? 1 : 0;
        dut.df_ckpt_restore_i = do_restore ? 1 : 0;
        dut.df_ckpt_restore_id_i = restore_id;

        // 3. Random 4-wide allocation bundle (mixing INC/DEC, CLC/STC, ADD/SUB, readers)
        uint8_t av = 0, aw_cf = 0, aw_sp = 0, ar_cf = 0, ar_sp = 0;
        int n_lanes = static_cast<int>(rng() % 5);  // 0..4
        for (int l = 0; l < n_lanes; ++l) {
            av |= static_cast<uint8_t>(1u << l);
            int kind = static_cast<int>(rng() % 5);
            if (kind == 0) {
                // INC/DEC: SPAZO only
                aw_sp |= static_cast<uint8_t>(1u << l);
            } else if (kind == 1) {
                // CLC/STC: CF only
                aw_cf |= static_cast<uint8_t>(1u << l);
            } else if (kind == 2) {
                // ADD/SUB: both CF and SPAZO
                aw_cf |= static_cast<uint8_t>(1u << l);
                aw_sp |= static_cast<uint8_t>(1u << l);
            } else if (kind == 3) {
                // ADC/SBB: reads CF, writes both
                ar_cf |= static_cast<uint8_t>(1u << l);
                aw_cf |= static_cast<uint8_t>(1u << l);
                aw_sp |= static_cast<uint8_t>(1u << l);
            } else {
                // Jcc / CMOV: reads CF and/or SPAZO, writes neither
                if (rng() & 1u) ar_cf |= static_cast<uint8_t>(1u << l);
                if (rng() & 1u) ar_sp |= static_cast<uint8_t>(1u << l);
            }
        }
        dut.df_alloc_valid_i = av;
        dut.df_alloc_wr_cf_i = aw_cf;
        dut.df_alloc_wr_spazo_i = aw_sp;
        dut.df_alloc_rd_cf_i = ar_cf;
        dut.df_alloc_rd_spazo_i = ar_sp;

        int need_cf = popcnt16(av & aw_cf);
        int need_sp = popcnt16(av & aw_sp);
        bool exp_ready = !do_flush && !do_restore &&
                         (popcnt16(ref.cf_free) >= need_cf) &&
                         (popcnt16(ref.sp_free) >= need_sp);

        // Optional branch checkpoint save on one of the allocated lanes (only when rename accepts bundle!)
        bool want_save = false;
        int save_slot = ref.free_ckpt_slot();
        uint8_t save_lane = 0;
        bool save_at_lane = false;
        if (exp_ready && n_lanes > 0 && save_slot >= 0 && ((rng() % 5) == 0)) {
            want_save = true;
            save_at_lane = ((rng() & 1u) != 0);
            save_lane = save_at_lane ? static_cast<uint8_t>(rng() % n_lanes) : static_cast<uint8_t>(n_lanes - 1);
            dut.df_ckpt_save_i = 1;
            dut.df_ckpt_save_id_i = static_cast<uint8_t>(save_slot);
            dut.df_ckpt_save_at_lane_en_i = save_at_lane ? 1 : 0;
            dut.df_ckpt_save_lane_i = save_lane;
        }

        // 4. Random 4-port execute reads (including tags being bypassed THIS cycle!)
        uint16_t rd_cf_tags = 0, rd_sp_tags = 0;
        for (int p = 0; p < 4; ++p) {
            uint8_t ct = static_cast<uint8_t>(rng() & 0xFu);
            uint8_t st = static_cast<uint8_t>(rng() & 0xFu);
            if (!wb_cf_chosen.empty() && (rng() & 1u)) ct = ref.rob[wb_cf_chosen[rng() % wb_cf_chosen.size()]].cf_tag;
            if (!wb_sp_chosen.empty() && (rng() & 1u)) st = ref.rob[wb_sp_chosen[rng() % wb_sp_chosen.size()]].spazo_tag;
            rd_cf_tags |= static_cast<uint16_t>(ct) << (p * 4);
            rd_sp_tags |= static_cast<uint16_t>(st) << (p * 4);
        }
        dut.df_rd_cf_tag_i = rd_cf_tags;
        dut.df_rd_spazo_tag_i = rd_sp_tags;

        // Evaluate combinational outputs BEFORE clock edge
        dut.eval();

        // Check 0-bubble wakeup masks & 4-port bypass reads against reference!
        uint16_t exp_cf_rdy_mask = 0;
        uint16_t exp_sp_rdy_mask = 0;
        for (int t = 0; t < 16; ++t) {
            bool r_cf = ref.cf_rdy[t];
            for (size_t idx : wb_cf_chosen) if (ref.rob[idx].cf_tag == t) r_cf = true;
            if (r_cf && !((ref.cf_free >> t) & 1u)) exp_cf_rdy_mask |= static_cast<uint16_t>(1u << t);

            bool r_sp = ref.sp_rdy[t];
            for (size_t idx : wb_sp_chosen) if (ref.rob[idx].spazo_tag == t) r_sp = true;
            if (r_sp && !((ref.sp_free >> t) & 1u)) exp_sp_rdy_mask |= static_cast<uint16_t>(1u << t);
        }
        CHECK(dut.df_cf_ready_mask_o == exp_cf_rdy_mask, "cyc %d: cf_ready_mask_o 0x%04x != 0x%04x",
              cyc, dut.df_cf_ready_mask_o, exp_cf_rdy_mask);
        CHECK(dut.df_spazo_ready_mask_o == exp_sp_rdy_mask, "cyc %d: spazo_ready_mask_o 0x%04x != 0x%04x",
              cyc, dut.df_spazo_ready_mask_o, exp_sp_rdy_mask);
        CHECK(dut.df_wb_cf_wake_valid_o == (do_flush ? 0 : wb_cf_v), "cyc %d: wb_cf_wake_valid mismatch", cyc);
        CHECK(dut.df_wb_spazo_wake_valid_o == (do_flush ? 0 : wb_sp_v), "cyc %d: wb_spazo_wake_valid mismatch", cyc);

        for (int p = 0; p < 4; ++p) {
            uint8_t ct = static_cast<uint8_t>((rd_cf_tags >> (p * 4)) & 0xFu);
            bool exp_r = ref.cf_rdy[ct];
            uint8_t exp_v = ref.cf_val[ct];
            for (int w = 0; w < 4; ++w) {
                if (((wb_cf_v >> w) & 1u) && (((wb_cf_t >> (w * 4)) & 0xFu) == ct)) {
                    exp_r = true;
                    exp_v = static_cast<uint8_t>((wb_cf_d >> w) & 1u);
                }
            }
            CHECK(((dut.df_rd_cf_ready_o >> p) & 1u) == (exp_r ? 1u : 0u), "cyc %d: rd_cf_ready[%d] mismatch", cyc, p);
            CHECK(((dut.df_rd_cf_val_o >> p) & 1u) == exp_v, "cyc %d: rd_cf_val[%d] mismatch", cyc, p);

            uint8_t st = static_cast<uint8_t>((rd_sp_tags >> (p * 4)) & 0xFu);
            bool exp_sr = ref.sp_rdy[st];
            uint8_t exp_sv = ref.sp_val[st];
            for (int w = 0; w < 4; ++w) {
                if (((wb_sp_v >> w) & 1u) && (((wb_sp_t >> (w * 4)) & 0xFu) == st)) {
                    exp_sr = true;
                    exp_sv = static_cast<uint8_t>((wb_sp_d >> (w * 5)) & 0x1Fu);
                }
            }
            CHECK(((dut.df_rd_spazo_ready_o >> p) & 1u) == (exp_sr ? 1u : 0u), "cyc %d: rd_spazo_ready[%d] mismatch", cyc, p);
            CHECK(((dut.df_rd_spazo_val_o >> (p * 5)) & 0x1Fu) == exp_sv, "cyc %d: rd_spazo_val[%d] mismatch", cyc, p);
        }

        // Verify alloc_ready and intra-bundle read forwarding (especially zero false CF/SPAZO stall!)
        CHECK(dut.df_alloc_ready_o == (exp_ready ? 1 : 0), "cyc %d: alloc_ready_o %u != %d", cyc, dut.df_alloc_ready_o, exp_ready);

        bool alloc_fire = (av != 0) && exp_ready;
        uint8_t cur_cf_spec = ref.spec_cf_tag;
        uint8_t cur_sp_spec = ref.spec_sp_tag;
        bool seen_cf_wr = false;
        bool seen_sp_wr = false;
        std::array<uint8_t, 4> lane_cf_tag{}, lane_sp_tag{};
        std::array<uint8_t, 4> lane_post_cf{}, lane_post_sp{};
        uint16_t cf_take_mask = 0, sp_take_mask = 0;

        if (alloc_fire) {
            ++stat_allocs;
            for (int l = 0; l < 4; ++l) {
                if ((ar_cf >> l) & 1u) {
                    uint8_t got_rt = static_cast<uint8_t>((dut.df_alloc_cf_rd_tag_o >> (l * 4)) & 0xFu);
                    CHECK(got_rt == cur_cf_spec, "cyc %d lane %d: CF rd_tag %u != %u", cyc, l, got_rt, cur_cf_spec);
                    if (seen_cf_wr) {
                        CHECK(((dut.df_alloc_cf_rd_ready_o >> l) & 1u) == 0, "cyc %d lane %d: CF rd_ready should be 0", cyc, l);
                    } else {
                        bool br = ref.cf_rdy[ref.spec_cf_tag];
                        for (size_t idx : wb_cf_chosen) if (ref.rob[idx].cf_tag == ref.spec_cf_tag) br = true;
                        CHECK(((dut.df_alloc_cf_rd_ready_o >> l) & 1u) == (br ? 1u : 0u),
                              "cyc %d lane %d: CF rd_ready false stall!", cyc, l);
                    }
                }
                if ((ar_sp >> l) & 1u) {
                    uint8_t got_rt = static_cast<uint8_t>((dut.df_alloc_spazo_rd_tag_o >> (l * 4)) & 0xFu);
                    CHECK(got_rt == cur_sp_spec, "cyc %d lane %d: SPAZO rd_tag %u != %u", cyc, l, got_rt, cur_sp_spec);
                    if (seen_sp_wr) {
                        CHECK(((dut.df_alloc_spazo_rd_ready_o >> l) & 1u) == 0, "cyc %d lane %d: SPAZO rd_ready should be 0", cyc, l);
                    } else {
                        bool br = ref.sp_rdy[ref.spec_sp_tag];
                        for (size_t idx : wb_sp_chosen) if (ref.rob[idx].spazo_tag == ref.spec_sp_tag) br = true;
                        CHECK(((dut.df_alloc_spazo_rd_ready_o >> l) & 1u) == (br ? 1u : 0u),
                              "cyc %d lane %d: SPAZO rd_ready false stall!", cyc, l);
                    }
                }

                bool do_wcf = ((av >> l) & 1u) && ((aw_cf >> l) & 1u);
                bool do_wsp = ((av >> l) & 1u) && ((aw_sp >> l) & 1u);
                CHECK(((dut.df_alloc_cf_wr_valid_o >> l) & 1u) == (do_wcf ? 1u : 0u),
                      "cyc %d lane %d: cf_wr_valid mismatch", cyc, l);
                CHECK(((dut.df_alloc_spazo_wr_valid_o >> l) & 1u) == (do_wsp ? 1u : 0u),
                      "cyc %d lane %d: spazo_wr_valid mismatch", cyc, l);
                if (do_wcf && !do_wsp) ++stat_clc;
                else if (!do_wcf && do_wsp) ++stat_inc;
                else if (do_wcf && do_wsp) ++stat_full;

                if (do_wcf) {
                    uint8_t nt = static_cast<uint8_t>((dut.df_alloc_cf_wr_tag_o >> (l * 4)) & 0xFu);
                    uint8_t ot = static_cast<uint8_t>((dut.df_alloc_cf_wr_old_tag_o >> (l * 4)) & 0xFu);
                    CHECK(((ref.cf_free >> nt) & 1u) == 1, "cyc %d: allocated non-free CF tag %u", cyc, nt);
                    CHECK(((cf_take_mask >> nt) & 1u) == 0, "cyc %d: duplicate CF tag %u in same bundle", cyc, nt);
                    CHECK(ot == cur_cf_spec, "cyc %d: CF old_tag mismatch", cyc);
                    cf_take_mask |= static_cast<uint16_t>(1u << nt);
                    lane_cf_tag[l] = nt;
                    cur_cf_spec = nt;
                    seen_cf_wr = true;
                }
                if (do_wsp) {
                    uint8_t nt = static_cast<uint8_t>((dut.df_alloc_spazo_wr_tag_o >> (l * 4)) & 0xFu);
                    uint8_t ot = static_cast<uint8_t>((dut.df_alloc_spazo_wr_old_tag_o >> (l * 4)) & 0xFu);
                    CHECK(((ref.sp_free >> nt) & 1u) == 1, "cyc %d: allocated non-free SPAZO tag %u", cyc, nt);
                    CHECK(((sp_take_mask >> nt) & 1u) == 0, "cyc %d: duplicate SPAZO tag %u in same bundle", cyc, nt);
                    CHECK(ot == cur_sp_spec, "cyc %d: SPAZO old_tag mismatch", cyc);
                    sp_take_mask |= static_cast<uint16_t>(1u << nt);
                    lane_sp_tag[l] = nt;
                    cur_sp_spec = nt;
                    seen_sp_wr = true;
                }
                lane_post_cf[l] = cur_cf_spec;
                lane_post_sp[l] = cur_sp_spec;
            }
        }

        // Apply clock edge to DUT
        tick(dut);

        // Advance Golden Reference Model identically!
        // A. Writeback
        for (size_t idx : wb_cf_chosen) {
            uint8_t t = ref.rob[idx].cf_tag;
            ref.rob[idx].cf_wb_done = true;
            ref.cf_val[t] = ref.rob[idx].cf_val;
            ref.cf_rdy[t] = true;
        }
        for (size_t idx : wb_sp_chosen) {
            uint8_t t = ref.rob[idx].spazo_tag;
            ref.rob[idx].spazo_wb_done = true;
            ref.sp_val[t] = ref.rob[idx].spazo_val;
            ref.sp_rdy[t] = true;
        }

        // B. Commit oldest cmt_cnt ROB entries
        uint16_t ret_cf_prom = 0, ret_cf_free = 0;
        uint16_t ret_sp_prom = 0, ret_sp_free = 0;
        for (int r = 0; r < cmt_cnt; ++r) {
            RobEntry e = ref.rob.front();
            ref.rob.pop_front();
            if (e.wr_cf) {
                ret_cf_free |= static_cast<uint16_t>(1u << ref.cmt_cf_tag);
                ref.cf_inf &= static_cast<uint16_t>(~(1u << e.cf_tag));
                ret_cf_prom |= static_cast<uint16_t>(1u << e.cf_tag);
                ref.cmt_cf_tag = e.cf_tag;
                ref.cmt_cf_val = ref.cf_val[e.cf_tag];
            }
            if (e.wr_spazo) {
                ret_sp_free |= static_cast<uint16_t>(1u << ref.cmt_sp_tag);
                ref.sp_inf &= static_cast<uint16_t>(~(1u << e.spazo_tag));
                ret_sp_prom |= static_cast<uint16_t>(1u << e.spazo_tag);
                ref.cmt_sp_tag = e.spazo_tag;
                ref.cmt_sp_val = ref.sp_val[e.spazo_tag];
            }
            if (e.has_ckpt) {
                ref.ckpts[e.ckpt_id] = CkptRef{};
            }
        }
        // Clear released ckpts from surviving ckpts' yckpts
        for (int c = 0; c < 4; ++c) {
            if (ref.ckpts[c].valid) {
                ref.ckpts[c].cf_ymask &= static_cast<uint16_t>(~ret_cf_prom);
                ref.ckpts[c].spazo_ymask &= static_cast<uint16_t>(~ret_sp_prom);
                ref.ckpts[c].yckpts &= static_cast<uint8_t>(~release_mask);
            }
        }

        // C. Flush / Restore / Alloc
        uint16_t cf_reclaim = ret_cf_free;
        uint16_t sp_reclaim = ret_sp_free;

        if (do_flush) {
            ++stat_flushes;
            cf_reclaim |= ref.cf_inf;
            sp_reclaim |= ref.sp_inf;
            ref.spec_cf_tag = ref.cmt_cf_tag;
            ref.spec_sp_tag = ref.cmt_sp_tag;
            ref.cf_inf = 0;
            ref.sp_inf = 0;
            ref.rob.clear();
            for (auto& c : ref.ckpts) c = CkptRef{};
        } else if (do_restore) {
            ++stat_restores;
            CkptRef ck = ref.ckpts[restore_id];
            cf_reclaim |= ck.cf_ymask;
            sp_reclaim |= ck.spazo_ymask;
            ref.spec_cf_tag = ck.cf_spec_tag;
            ref.spec_sp_tag = ck.spazo_spec_tag;
            ref.cf_inf &= static_cast<uint16_t>(~ck.cf_ymask);
            ref.sp_inf &= static_cast<uint16_t>(~ck.spazo_ymask);

            // Pop all ROB entries strictly younger than branch_seq
            while (!ref.rob.empty() && ref.rob.back().seq > ck.branch_seq) {
                ref.rob.pop_back();
            }
            // Clear branch_seq's own ckpt ownership on ROB entry
            if (!ref.rob.empty() && ref.rob.back().seq == ck.branch_seq && ref.rob.back().has_ckpt) {
                ref.rob.back().has_ckpt = false;
            }
            for (int c = 0; c < 4; ++c) {
                if (c == restore_id || ((ck.yckpts >> c) & 1u)) {
                    ref.ckpts[c] = CkptRef{};
                } else if (ref.ckpts[c].valid) {
                    ref.ckpts[c].cf_ymask &= static_cast<uint16_t>(~ck.cf_ymask);
                    ref.ckpts[c].spazo_ymask &= static_cast<uint16_t>(~ck.spazo_ymask);
                    ref.ckpts[c].yckpts &= static_cast<uint8_t>(~(ck.yckpts | (1u << restore_id)));
                }
            }
        } else if (alloc_fire) {
            ref.spec_cf_tag = cur_cf_spec;
            ref.spec_sp_tag = cur_sp_spec;
            ref.cf_inf |= cf_take_mask;
            ref.sp_inf |= sp_take_mask;

            // Update existing older checkpoints BEFORE saving new checkpoint
            for (int c = 0; c < 4; ++c) {
                if (ref.ckpts[c].valid) {
                    ref.ckpts[c].cf_ymask |= cf_take_mask;
                    ref.ckpts[c].spazo_ymask |= sp_take_mask;
                    if (want_save) ref.ckpts[c].yckpts |= static_cast<uint8_t>(1u << save_slot);
                }
            }

            uint64_t saved_br_seq = 0;
            for (int l = 0; l < n_lanes; ++l) {
                RobEntry ne;
                ne.seq = ref.next_seq++;
                ne.wr_cf = ((aw_cf >> l) & 1u) != 0;
                ne.cf_tag = lane_cf_tag[l];
                ne.wr_spazo = ((aw_sp >> l) & 1u) != 0;
                ne.spazo_tag = lane_sp_tag[l];
                if (want_save && l == save_lane) {
                    ne.has_ckpt = true;
                    ne.ckpt_id = static_cast<uint8_t>(save_slot);
                    saved_br_seq = ne.seq;
                }
                ref.rob.push_back(ne);
            }

            if (want_save) {
                ++stat_ckpts;
                CkptRef nck;
                nck.valid = true;
                nck.branch_seq = saved_br_seq;
                nck.cf_spec_tag = save_at_lane ? lane_post_cf[save_lane] : cur_cf_spec;
                nck.spazo_spec_tag = save_at_lane ? lane_post_sp[save_lane] : cur_sp_spec;
                nck.cf_ymask = 0;
                nck.spazo_ymask = 0;
                if (save_at_lane) {
                    for (int j = save_lane + 1; j < n_lanes; ++j) {
                        if ((aw_cf >> j) & 1u) nck.cf_ymask |= static_cast<uint16_t>(1u << lane_cf_tag[j]);
                        if ((aw_sp >> j) & 1u) nck.spazo_ymask |= static_cast<uint16_t>(1u << lane_sp_tag[j]);
                    }
                }
                nck.yckpts = 0;
                ref.ckpts[save_slot] = nck;
            }
        } else if (want_save) {
            // Note: want_save is only true when n_lanes > 0, and if alloc didn't fire (stall),
            // DUT STILL fires ckpt_save_i if driven! Wait: in a real pipeline rename only drives
            // ckpt_save_i when alloc_ready_o == 1; let's verify our DUT & model stay aligned!
            // If !alloc_fire, DUT saves spec_tag_q with ytags=0.
            // To match real rename protocol cleanly, we check below whether want_save fired.
            // Even better, we update ref identically:
            ++stat_ckpts;
            for (int c = 0; c < 4; ++c) {
                if (ref.ckpts[c].valid) ref.ckpts[c].yckpts |= static_cast<uint8_t>(1u << save_slot);
            }
            CkptRef nck;
            nck.valid = true;
            nck.branch_seq = ref.rob.empty() ? 0 : ref.rob.back().seq;
            nck.cf_spec_tag = ref.spec_cf_tag;
            nck.spazo_spec_tag = ref.spec_sp_tag;
            ref.ckpts[save_slot] = nck;
        }

        ref.cf_free = static_cast<uint16_t>((ref.cf_free & ~cf_take_mask) | cf_reclaim);
        ref.sp_free = static_cast<uint16_t>((ref.sp_free & ~sp_take_mask) | sp_reclaim);
        for (int t = 0; t < 16; ++t) {
            if (((cf_take_mask | cf_reclaim) >> t) & 1u) ref.cf_rdy[t] = false;
            if (((sp_take_mask | sp_reclaim) >> t) & 1u) ref.sp_rdy[t] = false;
        }

        // Verify post-edge DUT state matches Golden Model + Conservation 100%!
        if (!check_df_conservation(dut, "random_stress")) return false;
        CHECK(dut.df_cmt_cf_tag_o == ref.cmt_cf_tag, "cyc %d: cmt_cf_tag %u != %u", cyc, dut.df_cmt_cf_tag_o, ref.cmt_cf_tag);
        CHECK(dut.df_spec_cf_tag_o == ref.spec_cf_tag, "cyc %d: spec_cf_tag %u != %u", cyc, dut.df_spec_cf_tag_o, ref.spec_cf_tag);
        CHECK(dut.df_cf_free_mask_o == ref.cf_free, "cyc %d: cf_free_mask 0x%04x != 0x%04x", cyc, dut.df_cf_free_mask_o, ref.cf_free);
        CHECK(dut.df_cf_in_flight_mask_o == ref.cf_inf, "cyc %d: cf_inf_mask 0x%04x != 0x%04x", cyc, dut.df_cf_in_flight_mask_o, ref.cf_inf);
        CHECK(dut.df_csr_cf_rdata_o == ref.cmt_cf_val, "cyc %d: cmt_cf_val %u != %u", cyc, dut.df_csr_cf_rdata_o, ref.cmt_cf_val);

        CHECK(dut.df_cmt_spazo_tag_o == ref.cmt_sp_tag, "cyc %d: cmt_spazo_tag %u != %u", cyc, dut.df_cmt_spazo_tag_o, ref.cmt_sp_tag);
        CHECK(dut.df_spec_spazo_tag_o == ref.spec_sp_tag, "cyc %d: spec_spazo_tag %u != %u", cyc, dut.df_spec_spazo_tag_o, ref.spec_sp_tag);
        CHECK(dut.df_spazo_free_mask_o == ref.sp_free, "cyc %d: spazo_free_mask 0x%04x != 0x%04x", cyc, dut.df_spazo_free_mask_o, ref.sp_free);
        CHECK(dut.df_spazo_in_flight_mask_o == ref.sp_inf, "cyc %d: spazo_inf_mask 0x%04x != 0x%04x", cyc, dut.df_spazo_in_flight_mask_o, ref.sp_inf);
        CHECK(dut.df_csr_spazo_rdata_o == ref.cmt_sp_val, "cyc %d: cmt_spazo_val 0x%02x != 0x%02x", cyc, dut.df_csr_spazo_rdata_o, ref.cmt_sp_val);
    }

    std::printf("  [PASS] mosaic_dual_flags_rename: 50,000 cycles (allocs=%llu, inc=%llu, clc=%llu, full=%llu, wbs=%llu, commits=%llu, ckpts=%llu, restores=%llu, flushes=%llu)\n",
                (unsigned long long)stat_allocs, (unsigned long long)stat_inc,
                (unsigned long long)stat_clc, (unsigned long long)stat_full,
                (unsigned long long)stat_wbs, (unsigned long long)stat_commits,
                (unsigned long long)stat_ckpts, (unsigned long long)stat_restores,
                (unsigned long long)stat_flushes);
    return true;
}

// ----------------------------------------------------------------------------
// Part 2: Enhanced `mosaic_alu` Reference & Tests
// ----------------------------------------------------------------------------
enum AluOp : uint8_t {
    ALU_ADD = 0, ALU_SUB = 1, ALU_SLL = 2, ALU_SLT = 3, ALU_SLTU = 4,
    ALU_XOR = 5, ALU_SRL = 6, ALU_SRA = 7, ALU_OR = 8, ALU_AND = 9,
    ALU_ADDW = 10, ALU_SUBW = 11, ALU_SLLW = 12, ALU_SRLW = 13, ALU_SRAW = 14,
    ALU_PASSB = 15, ALU_CZERO_EQZ = 16, ALU_CZERO_NEZ = 17,
    ALU_SH1ADD = 18, ALU_SH2ADD = 19, ALU_SH3ADD = 20,
    ALU_ANDN = 23, ALU_ORN = 24, ALU_XNOR = 25,
    ALU_ROLW = 50, ALU_RORW = 51
};

enum ExtOp : uint8_t {
    EXT_ADD_CARRY = 16,
    EXT_SUB_BORROW = 17,
    EXT_ALU_FLAGS_ADD = 18,
    EXT_ALU_FLAGS_SUB = 19,
    EXT_ALU_FLAGS_AND = 20,
    EXT_ALU_FLAGS_OR = 21,
    EXT_ALU_FLAGS_XOR = 22,
    EXT_TAG_GUARD_EQ = 23
};

struct SplitFlags {
    uint8_t cf = 0;
    uint8_t spazo = 0;  // {SF, PF, AF, ZF, OF}
};

static inline uint64_t mask_w(uint64_t v, int bits) {
    return (bits == 64) ? v : (v & ((1ULL << bits) - 1ULL));
}

static inline uint8_t sign_bit_w(uint64_t v, int bits) {
    return static_cast<uint8_t>((v >> (bits - 1)) & 1ULL);
}

static SplitFlags ref_add_sub_flags(uint64_t a, uint64_t b, bool is_sub, uint8_t cin, int bits) {
    unsigned __int128 aw = mask_w(a, bits);
    unsigned __int128 bw = mask_w(b, bits);
    unsigned __int128 res_full;
    uint8_t cf, af;
    if (!is_sub) {
        res_full = aw + bw + cin;
        cf = static_cast<uint8_t>((res_full >> bits) & 1u);
        af = static_cast<uint8_t>((((a & 0xFu) + (b & 0xFu) + cin) >> 4) & 1u);
    } else {
        unsigned __int128 sub_rhs = bw + cin;
        cf = (aw < sub_rhs) ? 1u : 0u;
        res_full = (aw - sub_rhs) & ((static_cast<unsigned __int128>(1) << bits) - 1u);
        af = ((a & 0xFu) < ((b & 0xFu) + cin)) ? 1u : 0u;
    }
    uint64_t r = static_cast<uint64_t>(mask_w(static_cast<uint64_t>(res_full), bits));
    uint8_t sf = sign_bit_w(r, bits);
    uint8_t zf = (r == 0) ? 1u : 0u;
    uint8_t pf = even_parity8(static_cast<uint8_t>(r & 0xFFu));
    uint8_t sa = sign_bit_w(a, bits);
    uint8_t sb_eff = is_sub ? (sign_bit_w(b, bits) ^ 1u) : sign_bit_w(b, bits);
    uint8_t of = ((sa == sb_eff) && (sf != sa)) ? 1u : 0u;

    SplitFlags f;
    f.cf = cf;
    f.spazo = static_cast<uint8_t>((sf << 4) | (pf << 3) | (af << 2) | (zf << 1) | of);
    return f;
}

static SplitFlags ref_logic_flags(uint64_t r, int bits) {
    uint64_t rw = mask_w(r, bits);
    uint8_t sf = sign_bit_w(rw, bits);
    uint8_t zf = (rw == 0) ? 1u : 0u;
    uint8_t pf = even_parity8(static_cast<uint8_t>(rw & 0xFFu));
    SplitFlags f;
    f.cf = 0;
    f.spazo = static_cast<uint8_t>((sf << 4) | (pf << 3) | (0u << 2) | (zf << 1) | 0u);
    return f;
}

static SplitFlags ref_shift_flags(uint64_t a, uint64_t b, int mode, int bits) {
    // mode: 0=SHL, 1=SRL, 2=SRA
    uint8_t sh = (bits == 64) ? static_cast<uint8_t>(b & 63u) : static_cast<uint8_t>(b & 31u);
    uint64_t aw = mask_w(a, bits);
    uint64_t r = 0;
    uint8_t cf = 0;
    uint8_t of = 0;

    if (mode == 0) {
        r = (sh >= bits) ? 0ULL : mask_w(aw << sh, bits);
        if (sh >= 1 && sh <= bits) cf = static_cast<uint8_t>((aw >> (bits - sh)) & 1ULL);
        if (sh == 1) of = static_cast<uint8_t>(sign_bit_w(r, bits) ^ cf);
    } else if (mode == 1) {
        r = (sh >= bits) ? 0ULL : (aw >> sh);
        if (sh >= 1 && sh <= bits) cf = static_cast<uint8_t>((aw >> (sh - 1)) & 1ULL);
        if (sh == 1) of = sign_bit_w(aw, bits);
    } else {
        uint8_t sgn = sign_bit_w(aw, bits);
        if (sh == 0) {
            r = aw;
            cf = 0;
        } else if (sh < bits) {
            uint64_t fill = sgn ? (mask_w(~0ULL, bits) & ~((1ULL << (bits - sh)) - 1ULL)) : 0ULL;
            r = (aw >> sh) | fill;
            cf = static_cast<uint8_t>((aw >> (sh - 1)) & 1ULL);
        } else {
            r = sgn ? mask_w(~0ULL, bits) : 0ULL;
            cf = (sh == bits) ? static_cast<uint8_t>((aw >> (bits - 1)) & 1ULL) : sgn;
        }
        of = 0;
    }

    uint8_t sf = sign_bit_w(r, bits);
    uint8_t zf = (r == 0) ? 1u : 0u;
    uint8_t pf = even_parity8(static_cast<uint8_t>(r & 0xFFu));
    SplitFlags f;
    f.cf = cf;
    f.spazo = static_cast<uint8_t>((sf << 4) | (pf << 3) | (0u << 2) | (zf << 1) | of);
    return f;
}

static void clear_alu_inputs(Vw4_v31_p4a_be_blocks_tb& dut) {
    dut.alu_a_i = 0;
    dut.alu_b_i = 0;
    dut.alu_op_i = 0;
    dut.alu_ext_valid_i = 0;
    dut.alu_ext_op_i = 0;
    dut.alu_cin_i = 0;
    dut.alu_flag_sz_i = 3;
    dut.alu_zext32_i = 0;
    dut.alu_cmov_en_i = 0;
    dut.alu_cmov_cond_i = 0;
    dut.alu_cmov_alt_i = 0;
    dut.alu_tag_guard_en_i = 0;
    dut.alu_tag_guard_mask_i = 0;
    dut.alu_tag_guard_exp_i = 0;
    dut.alu_flag_size_i = 3;
}

static bool run_alu_tests(Vw4_v31_p4a_be_blocks_tb& dut) {
    std::printf("[2/3] Testing enhanced mosaic_alu (zext32, cmov, tag_guard, 8/16/32/64b split flags)...\n");
    clear_alu_inputs(dut);

    // 1. zext32_i directed tests (kills MOSAIC_ALU_MUTANT_ZEXT32_SEXT)
    const uint8_t zext_ops[] = {ALU_ADDW, ALU_SUBW, ALU_SLLW, ALU_SRLW, ALU_SRAW, ALU_ADD, ALU_SUB, ALU_AND, ALU_OR, ALU_XOR};
    for (uint8_t op : zext_ops) {
        clear_alu_inputs(dut);
        dut.alu_a_i = 0xDEAD000080000000ULL;
        dut.alu_b_i = (op == ALU_SLLW || op == ALU_SRLW || op == ALU_SRAW) ? 0ULL : 0xCAFE000000000001ULL;
        dut.alu_op_i = op;
        dut.alu_zext32_i = 0;
        dut.eval();
        uint64_t res_default = dut.alu_result_o;

        dut.alu_zext32_i = 1;
        dut.eval();
        uint64_t exp_zext = res_default & 0xFFFFFFFFULL;
        CHECK(dut.alu_result_o == exp_zext, "zext32 op=%u: got 0x%016llx != 0x%016llx",
              op, (unsigned long long)dut.alu_result_o, (unsigned long long)exp_zext);
        CHECK((dut.alu_result_o >> 32) == 0ULL, "zext32 op=%u failed to zero upper 32 bits!", op);
        CHECK(dut.alu_zero_o == (exp_zext == 0 ? 1 : 0), "zext32 zero flag mismatch");
    }

    // Explicitly check ADDW(0x7FFF_FFFF, 1) -> 0x0000_0000_8000_0000 with zext32=1 vs 0xFFFF_FFFF_8000_0000 with zext32=0
    clear_alu_inputs(dut);
    dut.alu_a_i = 0x7FFFFFFFULL;
    dut.alu_b_i = 1ULL;
    dut.alu_op_i = ALU_ADDW;
    dut.alu_zext32_i = 0;
    dut.eval();
    CHECK(dut.alu_result_o == 0xFFFFFFFF80000000ULL, "ADDW default sext broken");
    dut.alu_zext32_i = 1;
    dut.eval();
    CHECK(dut.alu_result_o == 0x0000000080000000ULL, "ADDW zext32=1 broken!");

    // 2. cmov_en_i / cmov_cond_i / cmov_alt_i + native Zicond CZERO
    clear_alu_inputs(dut);
    dut.alu_a_i = 0x1122334455667788ULL;
    dut.alu_b_i = 0x0000000000000010ULL;
    dut.alu_op_i = ALU_ADD;
    dut.alu_cmov_en_i = 1;
    dut.alu_cmov_alt_i = 0xAABBCCDDEEFF0011ULL;
    dut.alu_cmov_cond_i = 1;
    dut.eval();
    CHECK(dut.alu_result_o == 0x1122334455667798ULL, "cmov cond=1 mismatch");
    dut.alu_cmov_cond_i = 0;
    dut.eval();
    CHECK(dut.alu_result_o == 0xAABBCCDDEEFF0011ULL, "cmov cond=0 mismatch");
    dut.alu_cmov_alt_i = 0;
    dut.eval();
    CHECK(dut.alu_result_o == 0 && dut.alu_zero_o == 1, "cmov zero flag mismatch");

    // P1-2: Post-CMOV zext32_i must zero upper 32 bits even when cmov_cond_i == 0 selects cmov_alt_i!
    dut.alu_zext32_i = 1;
    dut.alu_cmov_en_i = 1;
    dut.alu_cmov_cond_i = 0;
    dut.alu_cmov_alt_i = 0xDEADBEEF12345678ULL;
    dut.eval();
    CHECK(dut.alu_result_o == 0x0000000012345678ULL && dut.alu_zero_o == 0,
          "P1-2 post-cmov zext32 nonzero alt mismatch: got 0x%016llx zero=%u",
          (unsigned long long)dut.alu_result_o, dut.alu_zero_o);
    dut.alu_cmov_alt_i = 0xDEADBEEF00000000ULL;
    dut.eval();
    CHECK(dut.alu_result_o == 0ULL && dut.alu_zero_o == 1,
          "P1-2 post-cmov zext32 zero-low32 alt mismatch: got 0x%016llx zero=%u",
          (unsigned long long)dut.alu_result_o, dut.alu_zero_o);

    // P1-3: *W ops at default flag_size_i == 3 must clamp split flags to 32-bit!
    {
        const struct { uint8_t op; uint64_t a; uint64_t b; int kind; } w_cases[] = {
            {ALU_SRAW, 0xFFFFFFFF80000000ULL, 1ULL, 2},
            {ALU_SRAW, 0x0000000080000000ULL, 4ULL, 2},
            {ALU_SLLW, 0x0000000040000000ULL, 1ULL, 0},
            {ALU_SLLW, 0xFFFFFFFF80000001ULL, 1ULL, 0},
            {ALU_SRLW, 0xFFFFFFFF80000001ULL, 1ULL, 1},
            {ALU_ADDW, 0x000000007FFFFFFFULL, 1ULL, 3},
            {ALU_SUBW, 0x0000000080000000ULL, 1ULL, 4},
        };
        for (const auto& tc : w_cases) {
            clear_alu_inputs(dut);
            dut.alu_op_i = tc.op;
            dut.alu_a_i = tc.a;
            dut.alu_b_i = tc.b;
            dut.alu_flag_size_i = 3;  // default 64b port value must clamp to 32b on *W ops
            dut.eval();
            SplitFlags exp = (tc.kind <= 2)
                                 ? ref_shift_flags(tc.a, tc.b, tc.kind, 32)
                                 : ref_add_sub_flags(tc.a, tc.b, tc.kind == 4, 0, 32);
            CHECK(dut.alu_cf_o == exp.cf && dut.alu_spazo_o == exp.spazo,
                  "P1-3 *W flag_size=3 clamp failed op=%u: got (CF=%u,SPAZO=0x%02x) != (%u,0x%02x)",
                  tc.op, dut.alu_cf_o, dut.alu_spazo_o, exp.cf, exp.spazo);
        }
    }

    // Native RV64 Zicond CZERO_EQZ / CZERO_NEZ
    clear_alu_inputs(dut);
    dut.alu_a_i = 0x123456789ABCDEF0ULL;
    dut.alu_b_i = 0;
    dut.alu_op_i = ALU_CZERO_EQZ;
    dut.eval();
    CHECK(dut.alu_result_o == 0, "CZERO_EQZ b=0 mismatch");
    dut.alu_op_i = ALU_CZERO_NEZ;
    dut.eval();
    CHECK(dut.alu_result_o == 0x123456789ABCDEF0ULL, "CZERO_NEZ b=0 mismatch");

    // 3. Generic 64-bit Tag Guard (kills MOSAIC_ALU_MUTANT_TAG_GUARD_PASS) + EXT_TAG_GUARD_EQ
    clear_alu_inputs(dut);
    // NaN-box upper 16 bits tag check: expect 0xFFF9 in [63:48]
    dut.alu_a_i = 0xFFF9123456789ABCULL;
    dut.alu_tag_guard_en_i = 1;
    dut.alu_tag_guard_mask_i = 0xFFFF000000000000ULL;
    dut.alu_tag_guard_exp_i  = 0xFFF9DEADBEEFCAFEULL;  // lower unmasked bits must be ignored!
    dut.eval();
    CHECK(dut.alu_tag_guard_fail_o == 0, "tag_guard falsely failed on matching NaN-box");

    dut.alu_a_i = 0xFFF8123456789ABCULL;  // 1-bit mismatch in tag
    dut.eval();
    CHECK(dut.alu_tag_guard_fail_o == 1, "tag_guard failed to catch NaN-box mismatch!");

    dut.alu_tag_guard_en_i = 0;
    dut.eval();
    CHECK(dut.alu_tag_guard_fail_o == 0, "tag_guard fired when disabled!");

    // SmI low-bit tag check
    dut.alu_tag_guard_en_i = 1;
    dut.alu_tag_guard_mask_i = 0x3ULL;
    dut.alu_tag_guard_exp_i = 0x1ULL;
    dut.alu_a_i = 0x123456789ABCDEF1ULL;
    dut.eval();
    CHECK(dut.alu_tag_guard_fail_o == 0, "SmI tag_guard match failed");
    dut.alu_a_i = 0x123456789ABCDEF2ULL;
    dut.eval();
    CHECK(dut.alu_tag_guard_fail_o == 1, "SmI tag_guard mismatch not detected");

    // Legacy EXT_TAG_GUARD_EQ sanity
    clear_alu_inputs(dut);
    dut.alu_ext_valid_i = 1;
    dut.alu_ext_op_i = EXT_TAG_GUARD_EQ;
    dut.alu_a_i = 0xFFF9000000000000ULL;
    dut.alu_b_i = (1ULL << 48) | (0x0042ULL << 32) | (0xFFFFULL << 16) | 0xFFF9ULL;
    dut.eval();
    CHECK(dut.alu_result_o == 0, "EXT_TAG_GUARD_EQ match should return 0");
    dut.alu_a_i = 0xFFFA000000000000ULL;
    dut.eval();
    CHECK(dut.alu_result_o == 0xDEAD000000000042ULL, "EXT_TAG_GUARD_EQ mismatch token wrong");

    // EXT_FOLD_CSUM (RFC 1071 + CRC32C) bit-exact verification (2,000 random vectors)
    {
        std::mt19937_64 csum_rng(0xC3C31071ULL);
        for (int k = 0; k < 2000; ++k) {
            uint64_t va = (k == 0) ? 0xFFFFFFFFFFFFFFFFULL : csum_rng();
            uint64_t vb = (k == 0) ? 0xFFFFFFFFFFFF0000ULL : csum_rng();
            // RFC 1071 (b[0]=0)
            clear_alu_inputs(dut);
            dut.alu_ext_valid_i = 1;
            dut.alu_ext_op_i = 24;  // EXT_FOLD_CSUM
            dut.alu_a_i = va;
            dut.alu_b_i = vb & ~1ULL;
            dut.eval();
            uint32_t s = static_cast<uint32_t>(va & 0xFFFFu) +
                         static_cast<uint32_t>((va >> 16) & 0xFFFFu) +
                         static_cast<uint32_t>((va >> 32) & 0xFFFFu) +
                         static_cast<uint32_t>((va >> 48) & 0xFFFFu) +
                         static_cast<uint32_t>((vb >> 16) & 0xFFFFu);
            s = (s & 0xFFFFu) + (s >> 16);
            s = (s & 0xFFFFu) + (s >> 16);
            uint64_t exp_rfc = static_cast<uint64_t>((~s) & 0xFFFFu);
            CHECK(dut.alu_result_o == exp_rfc, "RFC1071 mismatch: got 0x%llx != 0x%llx",
                  (unsigned long long)dut.alu_result_o, (unsigned long long)exp_rfc);

            // CRC32C (b[0]=1)
            dut.alu_b_i = vb | 1ULL;
            dut.eval();
            uint32_t crc = static_cast<uint32_t>(vb >> 32) ^
                           static_cast<uint32_t>(va & 0xFFFFFFFFu) ^
                           static_cast<uint32_t>(va >> 32);
            for (int bit = 0; bit < 32; ++bit) {
                crc = (crc & 1u) ? ((crc >> 1) ^ 0x82F63B78u) : (crc >> 1);
            }
            CHECK(dut.alu_result_o == static_cast<uint64_t>(crc), "CRC32C mismatch: got 0x%llx != 0x%x",
                  (unsigned long long)dut.alu_result_o, crc);
        }
    }

    // 4. Exhaustive 8b/16b/32b/64b split flags across ADD/SUB/ADC/SBB/AND/OR/XOR/SHL/SHR/SRA
    const int widths[4] = {8, 16, 32, 64};
    std::mt19937_64 rng(0xA10F1A65ULL);

    const uint64_t edges[] = {
        0ULL, 1ULL, 0x7FULL, 0x80ULL, 0xFFULL,
        0x7FFFULL, 0x8000ULL, 0xFFFFULL,
        0x7FFFFFFFULL, 0x80000000ULL, 0xFFFFFFFFULL,
        0x7FFFFFFFFFFFFFFFULL, 0x8000000000000000ULL, 0xFFFFFFFFFFFFFFFFULL,
        0x000000000000000FULL, 0x0000000000000010ULL
    };

    // Boundary sweep for ADD/SUB across all 4 sizes
    for (int sz = 0; sz < 4; ++sz) {
        int bits = widths[sz];
        for (uint64_t a : edges) {
            for (uint64_t b : edges) {
                for (int is_sub = 0; is_sub < 2; ++is_sub) {
                    for (int cin = 0; cin < 2; ++cin) {
                        clear_alu_inputs(dut);
                        dut.alu_a_i = a;
                        dut.alu_b_i = b;
                        dut.alu_flag_size_i = static_cast<uint8_t>(sz);
                        if (cin == 0) {
                            dut.alu_op_i = is_sub ? ALU_SUB : ALU_ADD;
                        } else {
                            dut.alu_ext_valid_i = 1;
                            dut.alu_ext_op_i = is_sub ? EXT_SUB_BORROW : EXT_ADD_CARRY;
                            dut.alu_cin_i = 1;
                        }
                        dut.eval();
                        SplitFlags exp = ref_add_sub_flags(a, b, is_sub != 0, static_cast<uint8_t>(cin), bits);
                        CHECK(dut.alu_cf_o == exp.cf,
                              "arith CF mismatch sz=%d sub=%d cin=%d a=0x%llx b=0x%llx: got %u != %u",
                              bits, is_sub, cin, (unsigned long long)a, (unsigned long long)b, dut.alu_cf_o, exp.cf);
                        CHECK(dut.alu_spazo_o == exp.spazo,
                              "arith SPAZO mismatch sz=%d sub=%d cin=%d a=0x%llx b=0x%llx: got 0x%02x != 0x%02x",
                              bits, is_sub, cin, (unsigned long long)a, (unsigned long long)b, dut.alu_spazo_o, exp.spazo);
                    }
                }
            }
        }
    }

    // 20,000 randomized vectors across all op families, widths, zext32, cmov, tag_guard
    for (int i = 0; i < 20000; ++i) {
        clear_alu_inputs(dut);
        uint64_t a = rng();
        uint64_t b = rng();
        uint8_t sz = static_cast<uint8_t>(rng() & 3u);
        int bits = widths[sz];
        int cat = static_cast<int>(rng() % 10);

        dut.alu_a_i = a;
        dut.alu_b_i = b;
        dut.alu_flag_size_i = sz;

        SplitFlags exp{};
        if (cat == 0) {
            dut.alu_op_i = ALU_ADD;
            exp = ref_add_sub_flags(a, b, false, 0, bits);
        } else if (cat == 1) {
            dut.alu_op_i = ALU_SUB;
            exp = ref_add_sub_flags(a, b, true, 0, bits);
        } else if (cat == 2) {
            uint8_t cin = static_cast<uint8_t>(rng() & 1u);
            dut.alu_ext_valid_i = 1;
            dut.alu_ext_op_i = EXT_ADD_CARRY;
            dut.alu_cin_i = cin;
            exp = ref_add_sub_flags(a, b, false, cin, bits);
        } else if (cat == 3) {
            uint8_t cin = static_cast<uint8_t>(rng() & 1u);
            dut.alu_ext_valid_i = 1;
            dut.alu_ext_op_i = EXT_SUB_BORROW;
            dut.alu_cin_i = cin;
            exp = ref_add_sub_flags(a, b, true, cin, bits);
        } else if (cat == 4) {
            dut.alu_op_i = ALU_AND;
            exp = ref_logic_flags(a & b, bits);
        } else if (cat == 5) {
            dut.alu_op_i = ALU_OR;
            exp = ref_logic_flags(a | b, bits);
        } else if (cat == 6) {
            dut.alu_op_i = ALU_XOR;
            exp = ref_logic_flags(a ^ b, bits);
        } else if (cat == 7) {
            b = rng() & 63u;
            dut.alu_b_i = b;
            dut.alu_op_i = ALU_SLL;
            exp = ref_shift_flags(a, b, 0, bits);
        } else if (cat == 8) {
            b = rng() & 63u;
            dut.alu_b_i = b;
            dut.alu_op_i = ALU_SRL;
            exp = ref_shift_flags(a, b, 1, bits);
        } else {
            b = rng() & 63u;
            dut.alu_b_i = b;
            dut.alu_op_i = ALU_SRA;
            exp = ref_shift_flags(a, b, 2, bits);
        }

        // Also simultaneously exercise tag_guard on every random vector
        uint64_t mask = rng();
        uint64_t texp = (rng() & 1u) ? a : rng();
        bool tgen = ((rng() & 1u) != 0);
        dut.alu_tag_guard_en_i = tgen ? 1 : 0;
        dut.alu_tag_guard_mask_i = mask;
        dut.alu_tag_guard_exp_i = texp;

        // Also test zext32 and cmov
        bool z32 = ((rng() & 3u) == 0);
        bool cmen = ((rng() & 3u) == 0);
        bool cmcond = ((rng() & 1u) != 0);
        uint64_t cmalt = rng();
        dut.alu_zext32_i = z32 ? 1 : 0;
        dut.alu_cmov_en_i = cmen ? 1 : 0;
        dut.alu_cmov_cond_i = cmcond ? 1 : 0;
        dut.alu_cmov_alt_i = cmalt;

        dut.eval();

        CHECK(dut.alu_cf_o == exp.cf, "rand[%d] cat=%d sz=%d CF %u != %u", i, cat, bits, dut.alu_cf_o, exp.cf);
        CHECK(dut.alu_spazo_o == exp.spazo, "rand[%d] cat=%d sz=%d SPAZO 0x%02x != 0x%02x",
              i, cat, bits, dut.alu_spazo_o, exp.spazo);

        bool exp_tg_fail = tgen && (((a & mask) != (texp & mask)));
        CHECK(dut.alu_tag_guard_fail_o == (exp_tg_fail ? 1 : 0), "rand[%d] tag_guard_fail mismatch", i);

        if (cmen && !cmcond) {
            uint64_t exp_alt = z32 ? (cmalt & 0xFFFFFFFFULL) : cmalt;
            CHECK(dut.alu_result_o == exp_alt, "rand[%d] cmov alt mismatch: got 0x%016llx != 0x%016llx",
                  i, (unsigned long long)dut.alu_result_o, (unsigned long long)exp_alt);
            CHECK(dut.alu_zero_o == (exp_alt == 0ULL ? 1 : 0), "rand[%d] cmov zero mismatch", i);
        } else if (z32) {
            CHECK((dut.alu_result_o >> 32) == 0ULL, "rand[%d] zext32 upper 32b nonzero", i);
        }
        CHECK(dut.alu_zero_o == (dut.alu_result_o == 0ULL ? 1 : 0), "rand[%d] alu_zero != (result == 0)", i);
    }

    std::printf("  [PASS] mosaic_alu: directed zext32/cmov/tag_guard + 8/16/32/64b boundary sweep + 20,000 random vectors\n");
    return true;
}

// ----------------------------------------------------------------------------
// Part 3: 4:2 CSA AGU (`mosaic_csa_agu`) Reference & Tests
// ----------------------------------------------------------------------------
struct AguRefOut {
    uint64_t guest_off = 0;
    uint64_t va_raw = 0;
    uint64_t va_masked = 0;
    bool oob_fault = false;
};

static AguRefOut ref_agu(uint64_t seg, uint64_t rs1, uint64_t rs2, uint8_t scale,
                         uint64_t disp, bool addr32, bool linmem_en,
                         uint64_t lm_base, uint64_t lm_limit, uint8_t bytes,
                         bool pm_en, bool pm_paged, uint8_t pmlen) {
    AguRefOut o;
    uint64_t rs2_s = rs2 << (scale & 3u);
    uint64_t eff = seg + rs1 + rs2_s + disp;
    o.guest_off = addr32 ? (eff & 0xFFFFFFFFULL) : eff;

    if (linmem_en) {
        unsigned __int128 end66 = static_cast<unsigned __int128>(o.guest_off) +
                                  static_cast<unsigned __int128>(bytes);
        o.oob_fault = (bytes == 0) || (end66 > static_cast<unsigned __int128>(lm_limit));
        o.va_raw = lm_base + o.guest_off;
    } else {
        o.oob_fault = false;
        o.va_raw = o.guest_off;
    }

    o.va_masked = o.va_raw;
    if (pm_en) {
        if (pmlen == 7) {
            // PMLEN=7 (Supm/Ssnpm/Smnpm, sign bit 56)
            uint64_t lo = o.va_raw & ((1ULL << 57) - 1ULL);
            uint64_t ext = (pm_paged && ((o.va_raw >> 56) & 1ULL)) ? 0xFE00000000000000ULL : 0ULL;
            o.va_masked = ext | lo;
        } else if (pmlen == 8) {
            // PMLEN=8 (top-byte ignore, sign bit 55)
            uint64_t lo = o.va_raw & ((1ULL << 56) - 1ULL);
            uint64_t ext = (pm_paged && ((o.va_raw >> 55) & 1ULL)) ? 0xFF00000000000000ULL : 0ULL;
            o.va_masked = ext | lo;
        } else if (pmlen == 16) {
            // PMLEN=16 (sign bit 47)
            uint64_t lo = o.va_raw & ((1ULL << 48) - 1ULL);
            uint64_t ext = (pm_paged && ((o.va_raw >> 47) & 1ULL)) ? 0xFFFF000000000000ULL : 0ULL;
            o.va_masked = ext | lo;
        }
    }
    return o;
}

static bool eval_and_check_agu(Vw4_v31_p4a_be_blocks_tb& dut, const char* tag,
                               uint64_t seg, uint64_t rs1, uint64_t rs2, uint8_t scale,
                               uint64_t disp, bool addr32, bool linmem_en,
                               uint64_t lm_base, uint64_t lm_limit, uint8_t bytes,
                               bool pm_en, bool pm_paged, uint8_t pmlen) {
    dut.agu_seg_base_i = seg;
    dut.agu_rs1_i = rs1;
    dut.agu_rs2_i = rs2;
    dut.agu_scale_i = scale & 3u;
    dut.agu_disp_sext_i = disp;
    dut.agu_addr32_mask_i = addr32 ? 1 : 0;
    dut.agu_linmem_en_i = linmem_en ? 1 : 0;
    dut.agu_linmem_base_i = lm_base;
    dut.agu_linmem_limit_i = lm_limit;
    dut.agu_access_bytes_i = bytes & 0x1Fu;
    dut.agu_pmask_en_i = pm_en ? 1 : 0;
    dut.agu_pmask_paged_i = pm_paged ? 1 : 0;
    dut.agu_pmlen_i = pmlen & 0x1Fu;
    dut.eval();

    AguRefOut exp = ref_agu(seg, rs1, rs2, scale, disp, addr32, linmem_en,
                            lm_base, lm_limit, bytes, pm_en, pm_paged, pmlen);

    CHECK(dut.agu_guest_off_o == exp.guest_off, "%s: guest_off 0x%016llx != 0x%016llx",
          tag, (unsigned long long)dut.agu_guest_off_o, (unsigned long long)exp.guest_off);
    CHECK(dut.agu_va_raw_o == exp.va_raw, "%s: va_raw 0x%016llx != 0x%016llx",
          tag, (unsigned long long)dut.agu_va_raw_o, (unsigned long long)exp.va_raw);
    CHECK(dut.agu_va_masked_o == exp.va_masked, "%s: va_masked 0x%016llx != 0x%016llx",
          tag, (unsigned long long)dut.agu_va_masked_o, (unsigned long long)exp.va_masked);
    CHECK(dut.agu_oob_fault_o == (exp.oob_fault ? 1 : 0), "%s: oob_fault %u != %d",
          tag, dut.agu_oob_fault_o, exp.oob_fault ? 1 : 0);
    return true;
}

static bool run_agu_tests(Vw4_v31_p4a_be_blocks_tb& dut) {
    std::printf("[3/3] Testing mosaic_csa_agu (directed I08 wrap attacks + PMLEN + 10,000 random vectors)...\n");

    // 1. Scale tests & RV64 sh{1,2,3}add + ld macro-fusion (kills MOSAIC_AGU_MUTANT_SCALE_DROP)
    for (uint8_t s = 0; s < 4; ++s) {
        if (!eval_and_check_agu(dut, "rv64_shadd_ld", 0, 0x10000000ULL, 0x123ULL, s, 0x40ULL,
                                false, false, 0, 0, 8, false, true, 0)) return false;
        if (!eval_and_check_agu(dut, "sib_with_seg", 0x7F0000001000ULL, 0x2000ULL, 0x55ULL, s,
                                0xFFFFFFFFFFFFFF80ULL, false, false, 0, 0, 8, false, true, 0)) return false;
    }

    // 2. addr32_mask_i wrap tests (with & without linmem_en)
    if (!eval_and_check_agu(dut, "addr32_wrap", 0, 0x00000000FFFFF000ULL, 0x1000ULL, 1, 0x10ULL,
                            true, false, 0, 0, 4, false, true, 0)) return false;
    if (!eval_and_check_agu(dut, "addr32_linmem", 0, 0x00000000FFFFF000ULL, 0x1000ULL, 1, 0x10ULL,
                            true, true, 0x00004000FFFF0000ULL, 0x100000000ULL, 8, false, true, 0)) return false;

    // 3. 66-bit unsigned I08 Linear-Memory Wrap-Around Attacks (kills MOSAIC_AGU_MUTANT_I08_WRAP64!)
    // 0xFFFF_FFFF_FFFF_FFF8 + 8 == 0x1_0000_0000_0000_0000 > 0xFFFF_FFFF_FFFF_FFFF => MUST FAULT!
    if (!eval_and_check_agu(dut, "i08_wrap_8", 0, 0xFFFFFFFFFFFFFFF8ULL, 0, 0, 0,
                            false, true, 0x0000100000000000ULL, 0xFFFFFFFFFFFFFFFFULL, 8, false, true, 0)) return false;
    CHECK(dut.agu_oob_fault_o == 1, "i08_wrap_8 must assert oob_fault_o=1!");

    if (!eval_and_check_agu(dut, "i08_wrap_16", 0, 0xFFFFFFFFFFFFFFF8ULL, 0, 0, 0,
                            false, true, 0x0000100000000000ULL, 0xFFFFFFFFFFFFFFFFULL, 16, false, true, 0)) return false;
    CHECK(dut.agu_oob_fault_o == 1, "i08_wrap_16 must assert oob_fault_o=1!");

    // Exact boundary: limit - bytes (in-bounds) vs limit - bytes + 1 (OOB)
    const uint8_t szs[] = {1, 2, 4, 8, 16};
    const uint64_t lims[] = {0x10000ULL, 0x100000000ULL, 0xFFFFFFFFFFFFFFFFULL};
    for (uint64_t lim : lims) {
        for (uint8_t bs : szs) {
            if (!eval_and_check_agu(dut, "i08_exact_in", 0, lim - bs, 0, 0, 0,
                                    false, true, 0x0000200000000000ULL, lim, bs, false, true, 0)) return false;
            CHECK(dut.agu_oob_fault_o == 0, "exact limit-bytes must be in-bounds");

            if (!eval_and_check_agu(dut, "i08_exact_oob", 0, lim - bs + 1ULL, 0, 0, 0,
                                    false, true, 0x0000200000000000ULL, lim, bs, false, true, 0)) return false;
            CHECK(dut.agu_oob_fault_o == 1, "limit-bytes+1 must fault OOB");
        }
    }

    // access_bytes == 0 and limit < access_bytes
    if (!eval_and_check_agu(dut, "i08_zero_bytes", 0, 0, 0, 0, 0,
                            false, true, 0x10000ULL, 0x10000ULL, 0, false, true, 0)) return false;
    CHECK(dut.agu_oob_fault_o == 1, "access_bytes==0 must fault OOB");
    if (!eval_and_check_agu(dut, "i08_small_lim", 0, 0, 0, 0, 0,
                            false, true, 0x10000ULL, 7ULL, 8, false, true, 0)) return false;
    CHECK(dut.agu_oob_fault_o == 1, "limit < access_bytes must fault OOB");

    // 4. Pointer Masking PMLEN = 0 / 7 / 8 / 16 + unsupported values (bit-identical to mosaic_pmask.sv)
    const uint64_t tagged_addrs[] = {
        0xAB00000000001234ULL,  // sign bits 47,55,56 all 0
        0x55FF800000001234ULL,  // bit 55=1, bit 56=0, bit 47=1
        0x2201000000001234ULL,  // bit 56=1, bit 55=0, bit 47=0
        0x0000800000001234ULL,  // bit 47=1, bits 55,56=0
    };
    const uint8_t pmlen_vals[] = {0, 7, 8, 16, 1, 2, 3, 15, 31};
    for (uint64_t va : tagged_addrs) {
        for (uint8_t pml : pmlen_vals) {
            for (int paged = 0; paged < 2; ++paged) {
                if (!eval_and_check_agu(dut, "pmask_sweep", 0, va, 0, 0, 0,
                                        false, false, 0, 0, 8, true, paged != 0, pml)) return false;
                if (!eval_and_check_agu(dut, "pmask_off", 0, va, 0, 0, 0,
                                        false, false, 0, 0, 8, false, paged != 0, pml)) return false;
            }
        }
    }

    // 5. 10,000 randomized full-feature vectors
    std::mt19937_64 rng(0xC5AA600DULL);
    const uint8_t rand_pmlens[8] = {0, 7, 8, 16, 7, 8, 16, 12};
    for (int i = 0; i < 10000; ++i) {
        uint64_t seg = ((rng() % 3) == 0) ? 0ULL : rng();
        uint64_t rs1 = rng();
        uint64_t rs2 = rng();
        uint8_t scale = static_cast<uint8_t>(rng() & 3u);
        uint64_t disp = rng();
        bool addr32 = ((rng() & 3u) == 0);
        bool lm_en = ((rng() & 1u) != 0);
        uint64_t lm_base = rng();
        uint64_t lm_limit = ((rng() % 5) == 0) ? 0xFFFFFFFFFFFFFFFFULL : rng();
        uint8_t bytes = static_cast<uint8_t>(rng() % 17u);  // 0..16
        bool pm_en = ((rng() & 1u) != 0);
        bool pm_paged = ((rng() & 1u) != 0);
        uint8_t pmlen = rand_pmlens[rng() & 7u];

        // Inject extra near-limit & wrap-around vectors
        if ((i % 20) == 0 && lm_en && bytes > 0 && lm_limit >= bytes) {
            seg = 0;
            rs2 = 0;
            disp = 0;
            addr32 = false;
            rs1 = (lm_limit - bytes) + ((i % 40 == 0) ? 0ULL : 1ULL);
        }

        if (!eval_and_check_agu(dut, "agu_rand", seg, rs1, rs2, scale, disp, addr32,
                                lm_en, lm_base, lm_limit, bytes, pm_en, pm_paged, pmlen)) {
            return false;
        }
    }

    std::printf("  [PASS] mosaic_csa_agu: directed scale/addr32/I08-wrap/PMLEN + 10,000 random vectors\n");
    return true;
}

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vw4_v31_p4a_be_blocks_tb dut;

    bool ok1 = run_dual_flags_tests(dut);
    bool ok2 = ok1 && run_alu_tests(dut);
    bool ok3 = ok2 && run_agu_tests(dut);

    if (ok1 && ok2 && ok3 && g_failures == 0) {
        std::printf("PASS w4_v31_p4a_be_blocks checks=%llu failures=0\n",
                    (unsigned long long)g_checks);
        return 0;
    }
    std::fprintf(stderr, "FAIL w4_v31_p4a_be_blocks checks=%llu failures=%llu\n",
                 (unsigned long long)g_checks, (unsigned long long)g_failures);
    return 1;
}
