// ============================================================================
// tb_w4_ztso_snoop_banked.cpp -- Functional & equivalence verification of
// 14-FO4 3-stage deeply-pipelined 4-bank `w4_ztso_snoop_banked` against
// canonical `rtl/core/mosaic_ztso_snoop` (`LQ_DEPTH = 16`, `ROB_W = 6`).
// ============================================================================

#include "Vtb_w4_ztso_snoop_banked_top.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

static uint64_t xorshift64(uint64_t &s) {
  s ^= s << 13;
  s ^= s >> 7;
  s ^= s << 17;
  return s;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  Vtb_w4_ztso_snoop_banked_top tb;

  auto clear_inputs = [&]() {
    tb.ld_exec_valid_i = 0;
    tb.ld_exec_lq_idx_i = 0;
    tb.ld_exec_rob_i = 0;
    tb.ld_exec_pa_i = 0;
    tb.ld_retire_valid_i = 0;
    tb.ld_retire_lq_idx_i = 0;
    tb.ld_flush_valid_i = 0;
    tb.ld_flush_all_i = 0;
    tb.ld_flush_rob_i = 0;
    tb.snoop_inv_valid_i = 0;
    tb.snoop_inv_all_i = 0;
    tb.snoop_inv_pa_i = 0;
  };

  auto tick = [&]() {
    tb.clk_i = 0;
    tb.eval();
    tb.clk_i = 1;
    tb.eval();
  };

  auto fail = [&](const char *msg) {
    std::fprintf(stderr, "FAIL: %s\n", msg);
    std::exit(1);
  };

  tb.clk_i = 0;
  tb.rst_i = 1;
  tb.ztso_en_i = 0;
  tb.rob_head_i = 0;
  clear_inputs();
  for (int i = 0; i < 4; ++i) tick();
  tb.rst_i = 0;

  // -------------------------------------------------------------------------
  // Test 1: Zero-overhead RVWMO mode (ztso_en_i == 0)
  // -------------------------------------------------------------------------
  tb.ztso_en_i = 0;
  tb.ld_exec_valid_i = 1;
  tb.ld_exec_lq_idx_i = 3;
  tb.ld_exec_rob_i = 10;
  tb.ld_exec_pa_i = 0x123456789ABC0040ULL;
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = 0x123456789ABC0048ULL;
  for (int i = 0; i < 6; ++i) {
    tick();
    clear_inputs();
    if (tb.dut_replay_valid_o || tb.dut_tracked_valid_o || tb.dut_snoop_busy_o) {
      fail("RVWMO zero-overhead violation when ztso_en_i == 0");
    }
  }

  // Enable Ztso
  tb.ztso_en_i = 1;
  tick();

  // -------------------------------------------------------------------------
  // Test 2: Split-tag sensitivity (low-half flip, high-half flip, offset match)
  // -------------------------------------------------------------------------
  tb.rob_head_i = 50;
  const uint64_t base_pa = 0xCAFEBABE12345680ULL;  // CL offset = 0
  tb.ld_exec_valid_i = 1;
  tb.ld_exec_lq_idx_i = 11;  // bank 2, local 3
  tb.ld_exec_rob_i = 55;
  tb.ld_exec_pa_i = base_pa;
  tick();
  clear_inputs();
  tick();  // allow Stage 0 -> table update

  if (tb.dut_tracked_valid_o != (1u << 11)) {
    fail("Slot 11 not tracked after ld_exec");
  }

  // Flip bit 6 (lowest bit of tag_lo) -> MUST NOT hit
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = base_pa ^ (1ULL << 6);
  tick();
  clear_inputs();
  for (int i = 0; i < 5; ++i) {
    tick();
    if (tb.dut_replay_valid_o) fail("False hit on tag_lo mismatch");
  }

  // Flip bit 63 (highest bit of tag_hi) -> MUST NOT hit
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = base_pa ^ (1ULL << 63);
  tick();
  clear_inputs();
  for (int i = 0; i < 5; ++i) {
    tick();
    if (tb.dut_replay_valid_o) fail("False hit on tag_hi mismatch");
  }

  // Same cache line (different offset bits [5:0]) -> MUST hit after 3 pipe stages
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = base_pa | 0x3FULL;
  tick();
  clear_inputs();
  bool saw_hit = false;
  for (int i = 0; i < 6; ++i) {
    tick();
    if (tb.dut_replay_valid_o) {
      if (tb.dut_replay_rob_o != 55 || tb.dut_replay_lq_idx_o != 11) {
        fail("Wrong rob/lq_idx on cache-line offset match");
      }
      saw_hit = true;
    }
  }
  if (!saw_hit) fail("Missed hit on same cache-line snoop");
  if (tb.dut_tracked_valid_o != 0) fail("Slot 11 did not self-clear after replay");

  // -------------------------------------------------------------------------
  // Test 3: Same-cycle exec + snoop caught, same-cycle retire immune
  // -------------------------------------------------------------------------
  tb.rob_head_i = 60;
  tb.ld_exec_valid_i = 1;
  tb.ld_exec_lq_idx_i = 15;
  tb.ld_exec_rob_i = 2;  // wrapped past 63 -> age = (2 - 60) & 63 = 6
  tb.ld_exec_pa_i = 0x0000111122223340ULL;
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = 0x0000111122223340ULL;
  tick();
  clear_inputs();
  saw_hit = false;
  for (int i = 0; i < 6; ++i) {
    tick();
    if (tb.dut_replay_valid_o) {
      if (tb.dut_replay_rob_o != 2 || tb.dut_replay_lq_idx_o != 15) {
        fail("Wrong rob/lq_idx on same-cycle exec+snoop");
      }
      saw_hit = true;
    }
  }
  if (!saw_hit) fail("Missed same-cycle exec+snoop");

  // Load slot 4, then same-cycle retire + snoop -> MUST BE IMMUNE
  tb.ld_exec_valid_i = 1;
  tb.ld_exec_lq_idx_i = 4;
  tb.ld_exec_rob_i = 61;
  tb.ld_exec_pa_i = 0x0000AAAA55550000ULL;
  tick();
  clear_inputs();
  tick();

  tb.ld_retire_valid_i = 1;
  tb.ld_retire_lq_idx_i = 4;
  tb.snoop_inv_valid_i = 1;
  tb.snoop_inv_pa_i = 0x0000AAAA55550000ULL;
  tick();
  clear_inputs();
  for (int i = 0; i < 6; ++i) {
    tick();
    if (tb.dut_replay_valid_o) fail("Same-cycle retiring load triggered false replay");
  }

  // -------------------------------------------------------------------------
  // Test 4: 20,000 randomized full-16-entry equivalence checks vs mosaic_ztso_snoop
  // -------------------------------------------------------------------------
  // Reset both ref and dut cleanly before lockstep randomized snoop rounds
  tb.rst_i = 1;
  clear_inputs();
  for (int i = 0; i < 4; ++i) tick();
  tb.rst_i = 0;
  tb.ztso_en_i = 1;
  tick();

  uint64_t rng = 0x0123456789ABCDEFULL;
  const uint64_t pa_pool[4] = {
      0x0000000080001000ULL,
      0x0000000080002000ULL,
      0xFFFF8000DEAD0000ULL,
      0x5555AAAA11112200ULL,
  };

  uint64_t total_snoops = 0;
  uint64_t total_hits = 0;

  for (int round = 0; round < 5000; ++round) {
    uint8_t head = xorshift64(rng) & 0x3F;
    tb.rob_head_i = head;

    // Issue 1..5 random load exec / retire / flush ops
    int n_ops = 1 + (xorshift64(rng) % 5);
    for (int j = 0; j < n_ops; ++j) {
      uint64_t r = xorshift64(rng);
      clear_inputs();
      uint8_t kind = r & 0x7;
      if (kind < 5) {
        tb.ld_exec_valid_i = 1;
        tb.ld_exec_lq_idx_i = (r >> 3) & 0xF;
        tb.ld_exec_rob_i = (head + ((r >> 7) & 0x1F)) & 0x3F;
        tb.ld_exec_pa_i = pa_pool[(r >> 12) & 0x3] | ((r >> 14) & 0x3F);
      } else if (kind == 5) {
        tb.ld_retire_valid_i = 1;
        tb.ld_retire_lq_idx_i = (r >> 3) & 0xF;
      } else {
        tb.ld_flush_valid_i = 1;
        tb.ld_flush_all_i = (kind == 7) ? 1 : 0;
        tb.ld_flush_rob_i = (head + ((r >> 7) & 0x1F)) & 0x3F;
      }
      tick();
    }
    clear_inputs();
    tick();  // settle DUT stage-0 into table so ref & dut table match before snoop

    if (tb.dut_tracked_valid_o != tb.ref_tracked_valid_o) {
      std::fprintf(stderr, "PRE-SNOOP TRACKED MISMATCH round=%d ref=%04x dut=%04x\n",
                   round, tb.ref_tracked_valid_o, tb.dut_tracked_valid_o);
      return 1;
    }

    // Fire a snoop (sometimes with simultaneous exec or retire!)
    uint64_t rs = xorshift64(rng);
    clear_inputs();
    tb.snoop_inv_valid_i = 1;
    tb.snoop_inv_all_i = ((rs & 0x7) == 0) ? 1 : 0;
    tb.snoop_inv_pa_i = pa_pool[(rs >> 3) & 0x3] | ((rs >> 5) & 0x3F);
    if ((rs >> 11) & 1) {
      tb.ld_exec_valid_i = 1;
      tb.ld_exec_lq_idx_i = (rs >> 12) & 0xF;
      tb.ld_exec_rob_i = (head + ((rs >> 16) & 0x1F)) & 0x3F;
      tb.ld_exec_pa_i = pa_pool[(rs >> 21) & 0x3];
    }
    if ((rs >> 23) & 1) {
      tb.ld_retire_valid_i = 1;
      tb.ld_retire_lq_idx_i = (rs >> 24) & 0xF;
    }
    tick();
    ++total_snoops;

    // Ref produces registered replay immediately on next cycle; DUT takes 3 more cycles
    uint8_t exp_v = tb.ref_replay_valid_o;
    uint8_t exp_rob = tb.ref_replay_rob_o;
    uint8_t exp_idx = tb.ref_replay_lq_idx_o;
    uint16_t exp_tracked = tb.ref_tracked_valid_o;
    if (exp_v) ++total_hits;

    clear_inputs();
    // Advance 4 cycles to let DUT S0->S1->S2->S3 emit replay and self-clear table
    uint8_t got_v = 0, got_rob = 0, got_idx = 0;
    int got_cnt = 0;
    for (int c = 0; c < 5; ++c) {
      tick();
      if (tb.dut_replay_valid_o) {
        got_v = 1;
        got_rob = tb.dut_replay_rob_o;
        got_idx = tb.dut_replay_lq_idx_o;
        ++got_cnt;
      }
    }

    if (got_v != exp_v || got_cnt > 1 ||
        (exp_v && (got_rob != exp_rob || got_idx != exp_idx))) {
      std::fprintf(stderr,
                   "REPLAY MISMATCH round=%d exp=(v=%u rob=%u idx=%u) got=(v=%u cnt=%d rob=%u idx=%u)\n",
                   round, exp_v, exp_rob, exp_idx, got_v, got_cnt, got_rob, got_idx);
      return 1;
    }
    if (tb.dut_tracked_valid_o != exp_tracked) {
      std::fprintf(stderr, "POST-REPLAY TRACKED MISMATCH round=%d ref=%04x dut=%04x\n",
                   round, exp_tracked, tb.dut_tracked_valid_o);
      return 1;
    }
    if (tb.dut_replay_ctr_o != tb.ref_replay_ctr_o) {
      std::fprintf(stderr, "REPLAY CTR MISMATCH round=%d ref=%u dut=%u\n",
                   round, tb.ref_replay_ctr_o, tb.dut_replay_ctr_o);
      return 1;
    }
    if (tb.dut_snoop_busy_o) {
      fail("ztso_snoop_busy_o stuck high after pipeline drain");
    }
  }

  std::printf("PASS: w4_ztso_snoop_banked 100%% exact match vs canonical mosaic_ztso_snoop "
              "(%llu snoops, %llu replays, 0 mismatches)!\n",
              (unsigned long long)total_snoops, (unsigned long long)total_hits);
  return 0;
}
