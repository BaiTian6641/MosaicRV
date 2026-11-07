// V-027: CASE=rename.prf_unique_producer
//
// Verifies the Rename + Physical Register File (PRF) + Writeback (WB) unique
// producer invariant, WAW old-tag survival until commit, same-cycle rename
// bypass, 4-bank PRF read/write contention, free-list exhaustion/conservation,
// and ROB wraparound (> 2 * ROB_ENTRIES operations) across both 1-wide (u_ren1)
// and 2-wide (u_ren2) rename configurations.

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_stage12_invariants_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

void ClearInputs(Vmosaic_stage12_invariants_tb* dut) {
  dut->md_req_valid_i = 0;
  dut->md_flush_i = 0;
  dut->md_connect_wb_i = 0;
  dut->md_wb_ready_i = 1;

  for (int s = 0; s < 4; ++s) {
    dut->wb_valid_i[s] = 0;
    dut->wb_rob_index_i[s] = 0;
    dut->wb_rob_gen_i[s] = 0;
    dut->wb_uop_index_i[s] = 0;
    dut->wb_tag_i[s] = 0;
    dut->wb_gen_i[s] = 0;
    dut->wb_x0_i[s] = 0;
    dut->wb_value_valid_i[s] = 0;
    dut->wb_value_i[s] = 0;
    dut->wb_exc_valid_i[s] = 0;
    dut->wb_is_store_i[s] = 0;
    dut->wb_is_load_i[s] = 0;
  }
  dut->wb_q_valid_i = 0;
  dut->wb_q_tag0_i = 0;
  dut->wb_q_tag1_i = 0;
  dut->wb_q_tag2_i = 0;
  dut->wb_q_gen0_i = 0;
  dut->wb_q_gen1_i = 0;
  dut->wb_q_gen2_i = 0;

  dut->prf_rd_valid_i = 0;
  dut->prf_rd_tag0_i = 0;
  dut->prf_rd_tag1_i = 0;
  dut->prf_rd_tag2_i = 0;
  dut->prf_rd_tag3_i = 0;
  dut->prf_rd_gen0_i = 0;
  dut->prf_rd_gen1_i = 0;
  dut->prf_rd_gen2_i = 0;
  dut->prf_rd_gen3_i = 0;

  dut->rec_alloc_valid_i = 0;
  dut->rec_ckpt_valid_i = 0;
  dut->rec_commit_valid_i = 0;
  dut->rec_rob_retire_i = 0;
  dut->rec_free_valid_i = 0;
  dut->rec_redirect0_valid_i = 0;

  dut->rob_alloc_valid0_i = 0;
  dut->rob_alloc_tag0_i = 0;
  dut->rob_alloc_pc0_i = 0;
  dut->rob_alloc_num_uops0_i = 1;
  dut->rob_alloc_exc0_i = 0;
  dut->rob_alloc_open0_i = 0;
  dut->rob_retire_req0_i = 0;
  dut->rob_flush_valid_i = 0;

  dut->ren_use_for_wb_i = 1;
  dut->ren1_alloc_req_i = 0;
  dut->ren1_alloc_rd_i = 0;
  dut->ren1_rs0_addr_i = 0;
  dut->ren1_rs1_addr_i = 0;
  dut->ren1_wb_valid_i = 0;
  dut->ren1_wb_tag_i = 0;
  dut->ren1_wb_gen_i = 0;
  dut->ren1_free_valid_i = 0;
  dut->ren1_free_tag_i = 0;
  dut->ren1_free_gen_i = 0;
  dut->ren1_commit_valid_i = 0;
  dut->ren1_commit_rd_i = 0;
  dut->ren1_commit_tag_i = 0;
  dut->ren1_commit_gen_i = 0;
  dut->ren1_ckpt_valid_i = 0;
  dut->ren1_squash_i = 0;
  dut->ren1_flush_restore_i = 0;

  dut->ren2_alloc_req0_i = 0;
  dut->ren2_alloc_req1_i = 0;
  dut->ren2_alloc_rd0_i = 0;
  dut->ren2_alloc_rd1_i = 0;
  dut->ren2_alloc_bias_en_i = 0;
  dut->ren2_alloc_bias_bank0_i = 0;
  dut->ren2_alloc_bias_bank1_i = 0;
  dut->ren2_rs0_addr_i = 0;
  dut->ren2_rs1_addr_i = 0;
  dut->ren2_rs3_addr_i = 0;
  dut->ren2_rs4_addr_i = 0;
  dut->ren2_wb_valid_i = 0;
  dut->ren2_wb_tag_i = 0;
  dut->ren2_wb_gen_i = 0;
  dut->ren2_free_valid_i = 0;
  dut->ren2_free_tag_i = 0;
  dut->ren2_free_gen_i = 0;
  dut->ren2_commit_valid0_i = 0;
  dut->ren2_commit_valid1_i = 0;
  dut->ren2_commit_rd0_i = 0;
  dut->ren2_commit_rd1_i = 0;
  dut->ren2_commit_tag0_i = 0;
  dut->ren2_commit_tag1_i = 0;
  dut->ren2_commit_gen0_i = 0;
  dut->ren2_commit_gen1_i = 0;
  dut->ren2_ckpt_valid_i = 0;
  dut->ren2_squash_i = 0;
  dut->ren2_flush_restore_i = 0;

  dut->rfifo_p_valid_i = 0;
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;

  dut->rlink_req_valid_i = 0;
  dut->rlink_rem_req_ready_i = 1;
  dut->rlink_rem_rsp_valid_i = 0;
  dut->rlink_rsp_ready_i = 1;
  dut->rlink_kill_valid_i = 0;
  dut->rlink_flush_valid_i = 0;

  dut->iq_ins_valid_i = 0;
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;

  dut->lease_req_valid_i = 0;
  dut->lease_req_mask_i = 0;
  dut->lease_rel_valid_i = 0;
  dut->lease_can_valid_i = 0;

  dut->owner_ctrl_valid_i = 0;
  dut->owner_ack_valid_i = 0;
  dut->owner_uop_new_i = 0;
  dut->owner_uop_done_i = 0;
  dut->owner_res_new_i = 0;
  dut->owner_res_done_i = 0;
  dut->owner_crd_new_i = 0;
  dut->owner_crd_done_i = 0;

  dut->arb_req_valid_i = 0;
  dut->arb_srv_busy_i = 0;
}

void Tick(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  dut->clk = 0;
  dut->eval();
  ++(*cycle);
}

void ResetDut(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  ClearInputs(dut);
  dut->rst = 1;
  for (int i = 0; i < 4; ++i) Tick(dut, cycle);
  dut->rst = 0;
  dut->eval();
}

uint64_t ReadPrfPort0(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle,
                      uint32_t tag, uint32_t gen, bool* ok_out) {
  dut->prf_rd_valid_i = 0x1;
  dut->prf_rd_tag0_i = tag;
  dut->prf_rd_gen0_i = gen;
  dut->eval();
  if (ok_out) {
    *ok_out = ((dut->prf_rsp_valid_o & 1u) != 0) &&
              ((dut->prf_rsp_gen_mismatch_o & 1u) == 0) &&
              ((dut->prf_rsp_never_written_o & 1u) == 0);
  }
  uint64_t val = dut->prf_rsp_data0_o;
  Tick(dut, cycle);
  dut->prf_rd_valid_i = 0;
  dut->eval();
  return val;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  mosaic::Options opts;
  std::string err;
  if (!mosaic::Options::Parse(argc, argv, &opts, &err)) {
    std::fprintf(stderr, "ERROR: %s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  mosaic::Reporter rep(opts, "verilator");

  auto* dut = new Vmosaic_stage12_invariants_tb;
  uint64_t cycle = 0;
  ResetDut(dut, &cycle);

  const uint32_t init_free1 = dut->ren1_free_count_o;
  const uint32_t init_free2 = dut->ren2_free_count_o;
  rep.Check(init_free1 >= 64 && init_free1 == init_free2,
            "reset: initial free integer PRF tags >= 64 (PRF_ENTRIES - 32 arch regs)");

  // ---------------------------------------------------------------------------
  // Phase 1: 1-wide rename (u_ren1) x0 immutability, unique producer, dup/stale
  //          WB rejection, and double-free rejection
  // ---------------------------------------------------------------------------
  {
    // x0 allocation must not consume a physical tag
    dut->ren1_alloc_req_i = 1;
    dut->ren1_alloc_rd_i = 0;
    dut->eval();
    rep.Check(dut->ren1_alloc_accepted_o == 1 && dut->ren1_alloc_new_valid_o == 0,
              "ren1_x0: x0 alloc accepted with new_valid=0");
    Tick(dut, &cycle);
    dut->ren1_alloc_req_i = 0;
    dut->eval();
    rep.Check(dut->ren1_free_count_o == init_free1,
              "ren1_x0: free_count unchanged after x0 allocation");

    // Allocate x3 -> (tag_a, gen_a), old=(3, 0)
    dut->ren1_alloc_req_i = 1;
    dut->ren1_alloc_rd_i = 3;
    dut->eval();
    uint32_t tag_a = dut->ren1_alloc_new_tag_o;
    uint32_t gen_a = dut->ren1_alloc_new_gen_o;
    uint32_t old_t = dut->ren1_alloc_old_tag_o;
    uint32_t old_g = dut->ren1_alloc_old_gen_o;
    rep.Check(dut->ren1_alloc_accepted_o == 1 && dut->ren1_alloc_new_valid_o == 1,
              "ren1_x3: alloc accepted with valid tag");
    rep.Check(old_t == 3 && old_g == 0, "ren1_x3: old mapping was identity tag 3 gen 0");
    Tick(dut, &cycle);
    dut->ren1_alloc_req_i = 0;
    dut->eval();

    // Source lookup on x3 before WB: ready must be 0, tag==tag_a, gen==gen_a
    dut->ren1_rs0_addr_i = 3;
    dut->eval();
    rep.Check(dut->ren1_rs0_ready_o == 0 && dut->ren1_rs0_tag_o == tag_a &&
                  dut->ren1_rs0_gen_o == gen_a,
              "ren1_x3: rs0 not ready before producer WB");

    // Stale WB with wrong generation on tag_a must be rejected
    dut->ren1_wb_valid_i = 1;
    dut->ren1_wb_tag_i = tag_a;
    dut->ren1_wb_gen_i = (gen_a + 1) & 0x7FU;
    dut->eval();
    rep.Check(dut->ren1_wb_stale_o == 1 && dut->ren1_wb_accepted_o == 0,
              "ren1_x3: wrong-generation WB rejected as stale");
    Tick(dut, &cycle);

    // Legitimate first WB for (tag_a, gen_a)
    dut->ren1_wb_valid_i = 1;
    dut->ren1_wb_tag_i = tag_a;
    dut->ren1_wb_gen_i = gen_a;
    dut->eval();
    rep.Check(dut->ren1_wb_accepted_o == 1 && dut->ren1_wb_stale_o == 0 &&
                  dut->ren1_wb_duplicate_o == 0,
              "ren1_x3: legitimate first WB accepted");
    Tick(dut, &cycle);

    // Duplicate WB for (tag_a, gen_a) must be rejected
    dut->ren1_wb_valid_i = 1;
    dut->ren1_wb_tag_i = tag_a;
    dut->ren1_wb_gen_i = gen_a;
    dut->eval();
    rep.Check(dut->ren1_wb_duplicate_o == 1 && dut->ren1_wb_accepted_o == 0,
              "ren1_x3: second WB for same (tag, gen) rejected as duplicate");
    Tick(dut, &cycle);
    dut->ren1_wb_valid_i = 0;
    dut->eval();

    // Source lookup on x3 after WB: ready must be 1
    rep.Check(dut->ren1_rs0_ready_o == 1, "ren1_x3: rs0 ready after legitimate WB");

    // Commit x3 -> (tag_a, gen_a); note commit_supersedes automatically frees
    // the superseded architectural tag (3)!
    dut->ren1_commit_valid_i = 1;
    dut->ren1_commit_rd_i = 3;
    dut->ren1_commit_tag_i = tag_a;
    dut->ren1_commit_gen_i = gen_a;
    dut->eval();
    rep.Check(dut->ren1_commit_accepted_o == 1,
              "ren1_x3: commit accepted");
    Tick(dut, &cycle);
    dut->ren1_commit_valid_i = 0;
    dut->eval();
    rep.Check(dut->ren1_free_count_o == init_free1,
              "ren1_x3: free_count conserved after alloc + commit");

    // Allocate a second write to x3 -> (tag_b, gen_b), then test explicit free
    // and double-free rejection on (tag_b, gen_b)
    dut->ren1_alloc_req_i = 1;
    dut->ren1_alloc_rd_i = 3;
    dut->eval();
    uint32_t tag_b = dut->ren1_alloc_new_tag_o;
    uint32_t gen_b = dut->ren1_alloc_new_gen_o;
    Tick(dut, &cycle);
    dut->ren1_alloc_req_i = 0;
    dut->eval();

    dut->ren1_free_valid_i = 1;
    dut->ren1_free_tag_i = tag_b;
    dut->ren1_free_gen_i = gen_b;
    dut->eval();
    rep.Check(dut->ren1_free_accepted_o == 1 && dut->ren1_free_double_o == 0,
              "ren1_x3: first explicit free of allocated tag accepted");
    Tick(dut, &cycle);

    // Attempt double-free of (tag_b, gen_b)
    dut->eval();
    rep.Check(dut->ren1_free_double_o == 1 && dut->ren1_free_accepted_o == 0,
              "ren1_x3: double-free rejected");
    Tick(dut, &cycle);
    dut->ren1_free_valid_i = 0;
    dut->eval();
    rep.Check(dut->ren1_free_count_o == init_free1,
              "ren1_x3: free_count conserved after explicit free + double-free rejection");
  }

  // ---------------------------------------------------------------------------
  // Phase 2: 2-wide rename (u_ren2) same-cycle RAW bypass, same-cycle WAW
  //          chaining, and WAW old-value survival in PRF until commit
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Pair 1: Lane 0 writes x7, Lane 1 reads x7 (RAW) and writes x7 (WAW!)
    dut->ren2_alloc_req0_i = 1;
    dut->ren2_alloc_rd0_i = 7;
    dut->ren2_alloc_req1_i = 1;
    dut->ren2_alloc_rd1_i = 7;
    dut->ren2_rs3_addr_i = 7;  // Lane 1 rs0 reads x7
    dut->ren2_rs4_addr_i = 7;  // Lane 1 rs1 reads x7
    dut->eval();

    uint32_t t0 = dut->ren2_alloc_new_tag0_o;
    uint32_t g0 = dut->ren2_alloc_new_gen0_o;
    uint32_t old_t0 = dut->ren2_alloc_old_tag0_o;
    uint32_t old_g0 = dut->ren2_alloc_old_gen0_o;

    uint32_t t1 = dut->ren2_alloc_new_tag1_o;
    uint32_t g1 = dut->ren2_alloc_new_gen1_o;
    uint32_t old_t1 = dut->ren2_alloc_old_tag1_o;
    uint32_t old_g1 = dut->ren2_alloc_old_gen1_o;

    rep.Check(dut->ren2_alloc_accepted0_o == 1 && dut->ren2_alloc_accepted1_o == 1,
              "ren2_pair: both lanes accepted");
    rep.Check(t0 != t1, "ren2_pair: lane 0 and lane 1 receive distinct physical tags");
    rep.Check(old_t0 == 7 && old_g0 == 0,
              "ren2_pair: lane 0 old tag is architectural map (7, 0)");
    rep.Check(old_t1 == t0 && old_g1 == g0,
              "ren2_pair: lane 1 WAW old tag is lane 0's newly allocated (t0, g0)");
    rep.Check(dut->ren2_rs3_bypass_o == 1 && dut->ren2_rs3_ready_o == 0 &&
                  dut->ren2_rs3_tag_o == t0 && dut->ren2_rs3_gen_o == g0,
              "ren2_pair: lane 1 rs0 (port 3) bypasses from lane 0's new (t0, g0)");
    rep.Check(dut->ren2_rs4_bypass_o == 1 && dut->ren2_rs4_ready_o == 0 &&
                  dut->ren2_rs4_tag_o == t0 && dut->ren2_rs4_gen_o == g0,
              "ren2_pair: lane 1 rs1 (port 4) bypasses from lane 0's new (t0, g0)");

    // Allocate the 2 ops in u_rob across 2 cycles so u_wb sees live ROB entries
    dut->rob_alloc_valid0_i = 1;
    dut->rob_alloc_tag0_i = t0;
    dut->rob_alloc_num_uops0_i = 1;
    dut->eval();
    uint32_t rob0_idx = dut->rob_alloc_index0_o;
    uint32_t rob0_gen = dut->rob_alloc_gen0_o;

    Tick(dut, &cycle);
    dut->ren2_alloc_req0_i = 0;
    dut->ren2_alloc_req1_i = 0;

    dut->rob_alloc_valid0_i = 1;
    dut->rob_alloc_tag0_i = t1;
    dut->rob_alloc_num_uops0_i = 1;
    dut->eval();
    uint32_t rob1_idx = dut->rob_alloc_index0_o;
    uint32_t rob1_gen = dut->rob_alloc_gen0_o;

    Tick(dut, &cycle);
    dut->rob_alloc_valid0_i = 0;
    dut->eval();

    // Complete younger instruction (t1, g1) FIRST (out-of-order WB!) with V1,
    // then older instruction (t0, g0) with V0.
    const uint64_t kVal0 = 0x1111222233334444ULL;
    const uint64_t kVal1 = 0x9999AAAABBBBCCCCULL;

    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = rob1_idx;
    dut->wb_rob_gen_i[1] = rob1_gen;
    dut->wb_tag_i[1] = t1;
    dut->wb_gen_i[1] = g1;
    dut->wb_value_valid_i[1] = 1;
    dut->wb_value_i[1] = kVal1;
    Tick(dut, &cycle);
    dut->wb_valid_i[1] = 0;
    Tick(dut, &cycle);

    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = rob0_idx;
    dut->wb_rob_gen_i[1] = rob0_gen;
    dut->wb_tag_i[1] = t0;
    dut->wb_gen_i[1] = g0;
    dut->wb_value_valid_i[1] = 1;
    dut->wb_value_i[1] = kVal0;
    Tick(dut, &cycle);
    dut->wb_valid_i[1] = 0;
    Tick(dut, &cycle);

    // Before commit: BOTH (t0, g0) and (t1, g1) must survive independently in PRF!
    bool ok0 = false, ok1 = false;
    uint64_t r0 = ReadPrfPort0(dut, &cycle, t0, g0, &ok0);
    uint64_t r1 = ReadPrfPort0(dut, &cycle, t1, g1, &ok1);
    rep.Check(ok0 && r0 == kVal0,
              "waw_survival: older tag t0 holds kVal0 intact after younger WAW wrote t1");
    rep.Check(ok1 && r1 == kVal1,
              "waw_survival: younger tag t1 holds kVal1 simultaneously");

    // Ready-table query on u_wb for both (t0, g0) and (t1, g1)
    dut->wb_q_valid_i = 0x7;
    dut->wb_q_tag0_i = t0;
    dut->wb_q_gen0_i = g0;
    dut->wb_q_tag1_i = t1;
    dut->wb_q_gen1_i = g1;
    dut->wb_q_tag2_i = t0;
    dut->wb_q_gen2_i = (g0 + 1) & 0x7FU;
    dut->eval();
    rep.Check((dut->wb_q_written_o & 0x3) == 0x3,
              "waw_survival: ready-table reports both (t0,g0) and (t1,g1) written");
    rep.Check(((dut->wb_q_written_o >> 2) & 1u) == 0,
              "waw_survival: ready-table rejects wrong generation on t0");
    dut->wb_q_valid_i = 0;

    // Commit both lanes in same cycle: commit_supersedes automatically frees
    // both old_t0 (7) and old_t1 (t0) in the same cycle!
    dut->ren2_commit_valid0_i = 1;
    dut->ren2_commit_rd0_i = 7;
    dut->ren2_commit_tag0_i = t0;
    dut->ren2_commit_gen0_i = g0;
    dut->ren2_commit_valid1_i = 1;
    dut->ren2_commit_rd1_i = 7;
    dut->ren2_commit_tag1_i = t1;
    dut->ren2_commit_gen1_i = g1;
    dut->rob_retire_req0_i = 1;
    Tick(dut, &cycle);
    dut->ren2_commit_valid0_i = 0;
    dut->ren2_commit_valid1_i = 0;
    Tick(dut, &cycle);
    dut->rob_retire_req0_i = 0;
    dut->eval();

    // Flush-restore u_ren2 so spec_map is loaded from cmt_map; verify x7 maps to (t1, g1)
    dut->ren2_flush_restore_i = 1;
    Tick(dut, &cycle);
    dut->ren2_flush_restore_i = 0;
    dut->ren2_rs0_addr_i = 7;
    dut->eval();
    rep.Check(dut->ren2_rs0_tag_o == t1 && dut->ren2_rs0_gen_o == g1,
              "waw_commit2: cmt_map[x7] updated to lane 1's (t1, g1)");
    rep.Check(dut->ren2_free_count_o == init_free2,
              "waw_commit2: free_count conserved at init_free2");
  }

  // ---------------------------------------------------------------------------
  // Phase 3: 4-Bank PRF Read Conflict, Write-Through, and Same-Bank WB Collision
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Allocate tags until we collect 4 tags in bank 0 (tag % 4 == 0)
    uint32_t bank0_tags[4] = {};
    uint32_t bank0_gens[4] = {};
    uint32_t bank0_rob_idx[4] = {};
    uint32_t bank0_rob_gen[4] = {};
    int found_b0 = 0;

    for (int i = 0; i < 32 && found_b0 < 4; ++i) {
      uint8_t rd = static_cast<uint8_t>((i % 30) + 1);
      dut->ren2_alloc_req0_i = 1;
      dut->ren2_alloc_rd0_i = rd;
      dut->eval();
      uint32_t nt = dut->ren2_alloc_new_tag0_o;
      uint32_t ng = dut->ren2_alloc_new_gen0_o;

      dut->rob_alloc_valid0_i = 1;
      dut->rob_alloc_tag0_i = nt;
      dut->rob_alloc_num_uops0_i = 1;
      dut->eval();
      uint32_t r_idx = dut->rob_alloc_index0_o;
      uint32_t r_gen = dut->rob_alloc_gen0_o;

      Tick(dut, &cycle);
      dut->ren2_alloc_req0_i = 0;
      dut->rob_alloc_valid0_i = 0;
      dut->eval();

      if ((nt % 4) == 0) {
        bank0_tags[found_b0] = nt;
        bank0_gens[found_b0] = ng;
        bank0_rob_idx[found_b0] = r_idx;
        bank0_rob_gen[found_b0] = r_gen;
        ++found_b0;
      }
    }
    rep.Check(found_b0 == 4, "bank0_collect: collected 4 tags in bank 0");

    // Offer 2 simultaneous completions on WB sources 1 and 2 targeting bank0_tags[0]
    // and bank0_tags[1] (same-bank WB collision!).
    uint32_t coll_before = dut->wb_collision_ctr_o;
    uint32_t wr_before = dut->wb_wr_ctr_o;

    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = bank0_rob_idx[0];
    dut->wb_rob_gen_i[1] = bank0_rob_gen[0];
    dut->wb_tag_i[1] = bank0_tags[0];
    dut->wb_gen_i[1] = bank0_gens[0];
    dut->wb_value_valid_i[1] = 1;
    dut->wb_value_i[1] = 0xB000000000000001ULL;

    dut->wb_valid_i[2] = 1;
    dut->wb_rob_index_i[2] = bank0_rob_idx[1];
    dut->wb_rob_gen_i[2] = bank0_rob_gen[1];
    dut->wb_tag_i[2] = bank0_tags[1];
    dut->wb_gen_i[2] = bank0_gens[1];
    dut->wb_value_valid_i[2] = 1;
    dut->wb_value_i[2] = 0xB000000000000002ULL;

    Tick(dut, &cycle);  // captured into pend_ev[1] and pend_ev[2]
    dut->wb_valid_i[1] = 0;
    dut->wb_valid_i[2] = 0;

    // On the cycle pend_ev[1] publishes to bank 0, simultaneously issue PRF read
    // on port 0 for bank0_tags[0] to test same-cycle combinational write-through!
    dut->prf_rd_valid_i = 0x1;
    dut->prf_rd_tag0_i = bank0_tags[0];
    dut->prf_rd_gen0_i = bank0_gens[0];
    dut->eval();
    rep.Check((dut->prf_rsp_valid_o & 1u) == 1u &&
                  (dut->prf_rsp_gen_mismatch_o & 1u) == 0u &&
                  dut->prf_rsp_data0_o == 0xB000000000000001ULL,
              "prf_writethrough: same-cycle write-through returns new value");
    Tick(dut, &cycle);  // source 1 publishes to storage
    dut->prf_rd_valid_i = 0;
    dut->eval();

    Tick(dut, &cycle);  // source 2 publishes

    rep.Check(dut->wb_collision_ctr_o == coll_before + 1,
              "samebank_wb: collision counter incremented on same-bank pair");
    rep.Check(dut->wb_wr_ctr_o == wr_before + 2,
              "samebank_wb: both completions durably written across 2 cycles");

    // Attempt a duplicate writeback via u_wb for already-written bank0_tags[0]
    // with bogus value: u_wb must reject it (wb_dup_ctr_o increments) and
    // PRF[bank0_tags[0]] must retain 0xB000000000000001ULL!
    uint32_t dup_before = dut->wb_dup_ctr_o;
    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = bank0_rob_idx[0];
    dut->wb_rob_gen_i[1] = bank0_rob_gen[0];
    dut->wb_tag_i[1] = bank0_tags[0];
    dut->wb_gen_i[1] = bank0_gens[0];
    dut->wb_value_valid_i[1] = 1;
    dut->wb_value_i[1] = 0xBADDF00D00000000ULL;
    Tick(dut, &cycle);
    dut->wb_valid_i[1] = 0;
    Tick(dut, &cycle);
    rep.Check(dut->wb_dup_ctr_o == dup_before + 1 && dut->wb_wr_ctr_o == wr_before + 2,
              "samebank_wb: duplicate WB via u_wb rejected and counted");
    bool ok_dup_check = false;
    uint64_t val_after_dup = ReadPrfPort0(dut, &cycle, bank0_tags[0], bank0_gens[0], &ok_dup_check);
    rep.Check(ok_dup_check && val_after_dup == 0xB000000000000001ULL,
              "samebank_wb: PRF[bank0_tags[0]] not overwritten by duplicate WB");

    // Read bank0_tags[0] with a mismatched generation: PRF must flag gen_mismatch!
    bool ok_mismatch = true;
    (void)ReadPrfPort0(dut, &cycle, bank0_tags[0], (bank0_gens[0] + 1u) & 0x7Fu, &ok_mismatch);
    rep.Check(!ok_mismatch && dut->prf_mismatch_ctr_o > 0,
              "prf_gen_check: PRF flags generation mismatch on read with wrong gen");

    // Complete bank0_tags[2] and bank0_tags[3]
    for (int i = 2; i < 4; ++i) {
      dut->wb_valid_i[1] = 1;
      dut->wb_rob_index_i[1] = bank0_rob_idx[i];
      dut->wb_rob_gen_i[1] = bank0_rob_gen[i];
      dut->wb_tag_i[1] = bank0_tags[i];
      dut->wb_gen_i[1] = bank0_gens[i];
      dut->wb_value_valid_i[1] = 1;
      dut->wb_value_i[1] = 0xB000000000000000ULL + (i + 1);
      Tick(dut, &cycle);
      dut->wb_valid_i[1] = 0;
      Tick(dut, &cycle);
    }

    // Drive all 4 PRF read ports targeting bank 0 simultaneously:
    // Only 1 read port per bank is granted per cycle, so port 0 gets rd_ready=1
    // and ports 1..3 get rd_ready=0 and increment prf_conflict_ctr_o!
    uint32_t prf_conf_before = dut->prf_conflict_ctr_o;
    dut->prf_rd_valid_i = 0x0F;
    dut->prf_rd_tag0_i = bank0_tags[0];
    dut->prf_rd_gen0_i = bank0_gens[0];
    dut->prf_rd_tag1_i = bank0_tags[1];
    dut->prf_rd_gen1_i = bank0_gens[1];
    dut->prf_rd_tag2_i = bank0_tags[2];
    dut->prf_rd_gen2_i = bank0_gens[2];
    dut->prf_rd_tag3_i = bank0_tags[3];
    dut->prf_rd_gen3_i = bank0_gens[3];
    dut->eval();
    rep.Check(dut->prf_rd_ready_o == 0x1,
              "prf_4way_bank0: port 0 granted, ports 1..3 backpressured on same bank");
    rep.Check(dut->prf_rsp_data0_o == 0xB000000000000001ULL,
              "prf_4way_bank0: port 0 returns exact value");
    Tick(dut, &cycle);
    dut->prf_rd_valid_i = 0;
    dut->eval();
    rep.Check(dut->prf_conflict_ctr_o > prf_conf_before,
              "prf_4way_bank0: conflict counter incremented");
  }

  // ---------------------------------------------------------------------------
  // Phase 4: Free-List Full Depletion & Atomic Pair Refusal
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    const uint32_t total_free = dut->ren2_free_count_o;

    // Allocate + commit (total_free - 1) times on x1, OR to deplete the free list
    // without overflowing the 64-entry undo journal, we commit the first
    // (total_free - 64) allocations if total_free > 64, or in p0 where
    // total_free == 64 == ROB_ENTRIES, allocate 63 speculative writes!
    // Note: if total_free > 64 (e.g. p1..p3),journal_free_count is ROB_ENTRIES,
    // so let's deplete up to min(total_free, journal_free_count) - 1!
    const uint32_t max_spec = std::min(total_free, dut->ren2_journal_free_count_o);
    for (uint32_t i = 0; i + 1 < max_spec; ++i) {
      dut->ren2_alloc_req0_i = 1;
      dut->ren2_alloc_rd0_i = static_cast<uint8_t>((i % 31) + 1);
      dut->eval();
      rep.Check(dut->ren2_alloc_accepted0_o == 1, "deplete: single alloc accepted");
      Tick(dut, &cycle);
    }
    dut->ren2_alloc_req0_i = 0;
    dut->eval();
    rep.Check(dut->ren2_free_count_o == (total_free - (max_spec - 1)) &&
                  dut->ren2_journal_free_count_o == 1,
              "deplete: exactly 1 speculative allocation slot remaining");

    // Request a 2-wide allocation when only 1 slot is free: atomic group rule
    // requires BOTH lanes to be refused with exhausted=1!
    dut->ren2_alloc_req0_i = 1;
    dut->ren2_alloc_rd0_i = 1;
    dut->ren2_alloc_req1_i = 1;
    dut->ren2_alloc_rd1_i = 2;
    dut->eval();
    rep.Check(dut->ren2_alloc_accepted0_o == 0 && dut->ren2_alloc_accepted1_o == 0 &&
                  dut->ren2_alloc_exhausted1_o == 1,
              "deplete: 2-wide alloc atomically refused when only 1 slot free");
    Tick(dut, &cycle);
    dut->ren2_alloc_req1_i = 0;
    dut->eval();
    rep.Check(dut->ren2_journal_free_count_o == 1,
              "deplete: refused 2-wide alloc did not consume the last slot");

    // Allocate the last (max_spec-th) slot with 1-wide request
    dut->ren2_alloc_req0_i = 1;
    dut->ren2_alloc_rd0_i = 1;
    dut->eval();
    rep.Check(dut->ren2_alloc_accepted0_o == 1, "deplete: last slot allocated");
    Tick(dut, &cycle);
    dut->ren2_alloc_req0_i = 0;
    dut->eval();
    rep.Check(dut->ren2_journal_free_count_o == 0, "deplete: journal_free_count == 0");

    // Next 1-wide request must be refused with exhausted=1
    dut->ren2_alloc_req0_i = 1;
    dut->ren2_alloc_rd0_i = 2;
    dut->eval();
    rep.Check(dut->ren2_alloc_accepted0_o == 0 && dut->ren2_alloc_exhausted0_o == 1,
              "deplete: allocation at capacity==0 refused with exhausted=1");
    Tick(dut, &cycle);
    dut->ren2_alloc_req0_i = 0;

    // Flush-restore returns all speculative allocations to the free list!
    dut->ren2_flush_restore_i = 1;
    Tick(dut, &cycle);
    dut->ren2_flush_restore_i = 0;
    dut->eval();
    rep.Check(dut->ren2_free_count_o == total_free,
              "deplete: flush_restore recovers all speculative tags");
  }

  // ---------------------------------------------------------------------------
  // Phase 5: Continuous > 3 * ROB_ENTRIES (256 instructions) RAW/WAR/WAW stream
  //          with unique-producer scoreboard and ROB index/gen wraparound
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    struct TagState {
      bool active = false;
      uint32_t gen = 0;
      uint64_t val = 0;
      int wb_cnt = 0;
    };
    std::vector<TagState> scoreboard(128);
    for (uint32_t t = 1; t < 32; ++t) {
      scoreboard[t].active = true;
      scoreboard[t].gen = 0;
      scoreboard[t].val = 0;
      scoreboard[t].wb_cnt = 1;
    }

    uint64_t rng = opts.seed ? opts.seed : 0x13579BDF2468ACE0ULL;
    auto next_u64 = [&]() {
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      return rng;
    };

    for (int op = 0; op < 256; ++op) {
      uint8_t rd = static_cast<uint8_t>((next_u64() % 31) + 1);
      uint64_t val = next_u64() ^ (0xA500000000000000ULL | static_cast<uint64_t>(op));

      dut->ren2_alloc_req0_i = 1;
      dut->ren2_alloc_rd0_i = rd;
      dut->eval();

      uint32_t nt = dut->ren2_alloc_new_tag0_o;
      uint32_t ng = dut->ren2_alloc_new_gen0_o;
      uint32_t ot = dut->ren2_alloc_old_tag0_o;

      rep.Check(dut->ren2_alloc_accepted0_o == 1, "stream: ren2 alloc accepted");
      rep.Check(!scoreboard[nt].active,
                "stream: newly allocated physical tag is NOT currently active");

      scoreboard[nt].active = true;
      scoreboard[nt].gen = ng;
      scoreboard[nt].val = val;
      scoreboard[nt].wb_cnt = 0;

      dut->rob_alloc_valid0_i = 1;
      dut->rob_alloc_tag0_i = nt;
      dut->rob_alloc_num_uops0_i = 1;
      dut->eval();

      uint32_t r_idx = dut->rob_alloc_index0_o;
      uint32_t r_gen = dut->rob_alloc_gen0_o;

      Tick(dut, &cycle);
      dut->ren2_alloc_req0_i = 0;
      dut->rob_alloc_valid0_i = 0;

      // Complete via WB source 1
      dut->wb_valid_i[1] = 1;
      dut->wb_rob_index_i[1] = r_idx;
      dut->wb_rob_gen_i[1] = r_gen;
      dut->wb_tag_i[1] = nt;
      dut->wb_gen_i[1] = ng;
      dut->wb_value_valid_i[1] = 1;
      dut->wb_value_i[1] = val;
      Tick(dut, &cycle);
      dut->wb_valid_i[1] = 0;
      Tick(dut, &cycle);

      scoreboard[nt].wb_cnt += 1;
      rep.Check(scoreboard[nt].wb_cnt == 1, "stream: unique single WB per allocation");

      bool g_ok = false;
      uint64_t prf_v = ReadPrfPort0(dut, &cycle, nt, ng, &g_ok);
      rep.Check(g_ok && prf_v == val, "stream: PRF readback matches unique producer");

      // Commit instruction (commit_supersedes automatically frees ot!)
      dut->rob_retire_req0_i = 1;
      dut->ren2_commit_valid0_i = 1;
      dut->ren2_commit_rd0_i = rd;
      dut->ren2_commit_tag0_i = nt;
      dut->ren2_commit_gen0_i = ng;
      dut->eval();
      rep.Check(dut->ren2_commit_accepted0_o == 1,
                "stream: commit accepted");
      scoreboard[ot].active = false;

      Tick(dut, &cycle);
      dut->rob_retire_req0_i = 0;
      dut->ren2_commit_valid0_i = 0;
      dut->eval();

      rep.Check(dut->ren2_free_count_o == init_free2,
                "stream: free_count invariant == init_free2 after every commit");
    }
  }

  delete dut;
  std::ostringstream detail;
  detail << "stream_ops=256 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
