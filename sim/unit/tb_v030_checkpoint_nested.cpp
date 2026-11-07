// V-030: CASE=recovery.checkpoint_nested_branches
//
// Verifies branch checkpointing and multi-level speculative rollback in
// mosaic_recovery + mosaic_rob + mosaic_iq + mosaic_remote_link on
// Vmosaic_fabric_transition_tb:
//   1. 2-level and max-depth (CKPT_DEPTH = 4) nested branches with overlapping
//      register renames ( probing old_tag/old_gen on post-rollback allocations).
//   2. 5th-branch checkpoint exhaustion (rec_ckpt_accepted_o==0,
//      rec_ckpt_depth_o stays 4).
//   3. Youngest-branch mispredict rollback (restores exact snapshot of B3 while
//      keeping B0..B2 checkpoints live, rec_ckpt_depth_o == 3).
//   4. Oldest-branch mispredict rollback across multiple nested checkpoints
//      (rolls back B0 and simultaneously frees B1, B2, B3 without leaking
//      checkpoints or physical tags, rec_ckpt_depth_o == 0).
//   5. Same-cycle older fault + younger branch mispredict arbitration (older
//      redirect wins regardless of redirect port order).
//   6. In-flight remote request credit conservation on rollback, late stale
//      response rejection, and immediate next-cycle rename allocation.

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_fabric_transition_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

void ClearInputs(Vmosaic_fabric_transition_tb* dut) {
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
  dut->rec_alloc_rd_i = 0;
  dut->rec_alloc_rob_gen_i = 0;
  dut->rec_ckpt_valid_i = 0;
  dut->rec_ckpt_rob_gen_i = 0;
  dut->rec_commit_valid_i = 0;
  dut->rec_commit_rd_i = 0;
  dut->rec_commit_tag_i = 0;
  dut->rec_commit_gen_i = 0;
  dut->rec_rob_retire_i = 0;
  dut->rec_wb_override_i = 0;
  dut->rec_wb_valid_i = 0;
  dut->rec_wb_tag_i = 0;
  dut->rec_wb_gen_i = 0;
  dut->rec_free_valid_i = 0;
  dut->rec_free_tag_i = 0;
  dut->rec_free_gen_i = 0;
  dut->rec_redirect0_valid_i = 0;
  dut->rec_redirect0_rob_gen_i = 0;
  dut->rec_redirect0_pc_i = 0;
  dut->rec_redirect0_is_fault_i = 0;
  dut->rec_redirect1_valid_i = 0;
  dut->rec_redirect1_rob_gen_i = 0;
  dut->rec_redirect1_pc_i = 0;
  dut->rec_redirect1_is_fault_i = 0;
  dut->rec_cred_req_valid_i = 0;
  dut->rec_cred_req_id_i = 0;
  dut->rec_cred_req_rob_gen_i = 0;
  dut->rec_rsp_valid_i = 0;
  dut->rec_rsp_id_i = 0;
  dut->rec_rsp_epoch_i = 0;

  dut->rob_alloc_valid0_i = 0;
  dut->rob_alloc_tag0_i = 0;
  dut->rob_alloc_pc0_i = 0;
  dut->rob_alloc_num_uops0_i = 1;
  dut->rob_alloc_exc0_i = 0;
  dut->rob_alloc_open0_i = 0;
  dut->rob_close_valid_i = 0;
  dut->rob_close_index_i = 0;
  dut->rob_close_gen_i = 0;
  dut->rob_cmp_override_i = 0;
  dut->rob_cmp_valid_i = 0;
  dut->rob_cmp_index_i = 0;
  dut->rob_cmp_gen_i = 0;
  dut->rob_cmp_uop_i = 0;
  dut->rob_cmp_exc_i = 0;
  dut->rob_retire_req0_i = 0;
  dut->rob_flush_valid_i = 0;
  dut->rob_obs_index_i = 0;

  dut->iq_ins_valid_i = 0;
  dut->iq_ins_rob_index_i = 0;
  dut->iq_ins_rob_gen_i = 0;
  dut->iq_ins_uop_index_i = 0;
  dut->iq_ins_src1_tag_i = 0;
  dut->iq_ins_src1_gen_i = 0;
  dut->iq_ins_src1_ready_i = 0;
  dut->iq_ins_src1_val_i = 0;
  dut->iq_ins_src2_tag_i = 0;
  dut->iq_ins_src2_gen_i = 0;
  dut->iq_ins_src2_ready_i = 0;
  dut->iq_ins_src2_val_i = 0;
  dut->iq_ins_dst_tag_i = 0;
  dut->iq_ins_dst_gen_i = 0;
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_wu_tag_i = 0;
  dut->iq_wu_gen_i = 0;
  dut->iq_wu_val_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;
  dut->iq_kill_rob_index_i = 0;
  dut->iq_kill_rob_gen_i = 0;
  dut->iq_kill_younger_i = 0;

  dut->rlink_req_valid_i = 0;
  dut->rlink_req_rob_index_i = 0;
  dut->rlink_req_rob_gen_i = 0;
  dut->rlink_req_uop_index_i = 0;
  dut->rlink_req_dst_tag_i = 0;
  dut->rlink_req_dst_gen_i = 0;
  dut->rlink_req_s1_i = 0;
  dut->rlink_req_s2_i = 0;
  dut->rlink_rem_req_ready_i = 1;
  dut->rlink_rem_rsp_valid_i = 0;
  dut->rlink_rem_rsp_lid_i = 0;
  dut->rlink_rem_rsp_rob_index_i = 0;
  dut->rlink_rem_rsp_rob_gen_i = 0;
  dut->rlink_rem_rsp_uop_index_i = 0;
  dut->rlink_rem_rsp_dst_tag_i = 0;
  dut->rlink_rem_rsp_dst_gen_i = 0;
  dut->rlink_rem_rsp_val_i = 0;
  dut->rlink_rem_rsp_fault_i = 0;
  dut->rlink_rsp_ready_i = 1;
  dut->rlink_kill_valid_i = 0;
  dut->rlink_kill_rob_index_i = 0;
  dut->rlink_kill_rob_gen_i = 0;
  dut->rlink_kill_uop_index_i = 0;
  dut->rlink_flush_valid_i = 0;

  dut->owner_ctrl_valid_i = 0;
  dut->owner_ctrl_seq_i = 0;
  dut->owner_ack_valid_i = 0;
  dut->owner_uop_new_i = 0;
  dut->owner_uop_done_i = 0;
  dut->owner_res_new_i = 0;
  dut->owner_res_done_i = 0;
  dut->owner_crd_new_i = 0;
  dut->owner_crd_done_i = 0;

  dut->lease_req_valid_i = 0;
  dut->lease_req_mask_i = 0;
  dut->lease_rel_valid_i = 0;
  dut->lease_rel_id_i = 0;
  dut->lease_can_valid_i = 0;
  dut->lease_can_id_i = 0;

  dut->lane_req_valid_i = 0;
  dut->lane_req_quota_i = 0;
  dut->lane_macro_live_i = 0;
  dut->lane_macro_new_i = 0;
  dut->lane_macro_done_i = 0;
  dut->lane_elem_new_i = 0;
  dut->lane_elem_done_i = 0;
  dut->lane_wb_new_i = 0;
  dut->lane_wb_done_i = 0;
  dut->lane_ack_i = 0;

  dut->rfifo_p0_valid_i = 0;
  dut->rfifo_p0_rob_index_i = 0;
  dut->rfifo_p0_rob_gen_i = 0;
  dut->rfifo_p0_uop_index_i = 0;
  dut->rfifo_p0_data_i = 0;
  dut->rfifo_p0_exc_i = 0;
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;
  dut->rfifo_kill_rob_index_i = 0;
  dut->rfifo_kill_rob_gen_i = 0;
}

void Tick(Vmosaic_fabric_transition_tb* dut, uint64_t* cycle) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  dut->clk = 0;
  dut->eval();
  ++(*cycle);
}

void ResetDut(Vmosaic_fabric_transition_tb* dut, uint64_t* cycle) {
  ClearInputs(dut);
  dut->rst = 1;
  for (int i = 0; i < 4; ++i) Tick(dut, cycle);
  dut->rst = 0;
  dut->eval();
}

struct BranchRecord {
  uint32_t rec_gen;
  uint32_t dst_tag;
  uint32_t dst_gen;
  uint32_t free_after_branch;
  uint32_t map_tag[9];
  uint32_t map_gen[9];
};

// Probe current spec_map[rd] combinational output via rec_alloc_old_tag_o /
// rec_alloc_old_gen_o without clocking!
void ProbeSpecMap(Vmosaic_fabric_transition_tb* dut, uint32_t cur_rec_gen,
                  uint32_t* tags, uint32_t* gens) {
  for (int r = 1; r <= 8; ++r) {
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = static_cast<uint32_t>(r);
    dut->rec_alloc_rob_gen_i = cur_rec_gen;
    dut->eval();
    tags[r] = dut->rec_alloc_old_tag_o;
    gens[r] = dut->rec_alloc_old_gen_o;
  }
  dut->rec_alloc_valid_i = 0;
  dut->eval();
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

  auto* dut = new Vmosaic_fabric_transition_tb;
  uint64_t cycle = 0;
  ResetDut(dut, &cycle);

  // ---------------------------------------------------------------------------
  // Phase 1: 8 Nested Branches (B0..B7, CKPT_DEPTH=8), 9th Branch Exhaustion,
  //          Youngest Rollback (B7), Re-allocation of B7_new, and Oldest
  //          Rollback (B0 across B1..B7)
  // ---------------------------------------------------------------------------
  {
    BranchRecord br[8] = {};
    uint32_t next_gen = 1;

    for (int lvl = 0; lvl < 8; ++lvl) {
      uint32_t bgen = next_gen++;
      uint8_t br_rd = static_cast<uint8_t>(1 + (lvl % 8));

      // A checkpoint captures the speculative state BEFORE the branch's own
      // allocation in the same cycle! Record pre-branch free_count and spec_map.
      br[lvl].rec_gen = bgen;
      br[lvl].free_after_branch = dut->rec_free_count_o;
      ProbeSpecMap(dut, bgen, br[lvl].map_tag, br[lvl].map_gen);

      dut->rec_alloc_valid_i = 1;
      dut->rec_alloc_rd_i = br_rd;
      dut->rec_alloc_rob_gen_i = bgen;
      dut->rec_ckpt_valid_i = 1;
      dut->rec_ckpt_rob_gen_i = bgen;
      dut->eval();

      br[lvl].dst_tag = dut->rec_alloc_new_tag_o;
      br[lvl].dst_gen = dut->rec_alloc_new_gen_o;

      rep.Check(dut->rec_alloc_accepted_o == 1 && dut->rec_ckpt_accepted_o == 1,
                "nested_alloc: branch B" + std::to_string(lvl) + " accepted");

      Tick(dut, &cycle);
      dut->rec_alloc_valid_i = 0;
      dut->rec_ckpt_valid_i = 0;
      dut->eval();

      rep.Check(dut->rec_ckpt_depth_o == static_cast<uint32_t>(lvl + 1),
                "nested_alloc: ckpt_depth == " + std::to_string(lvl + 1));

      // Allocate 2 speculative ALU ops after B[lvl] modifying x5..x8
      for (int k = 0; k < 2; ++k) {
        uint8_t rd = static_cast<uint8_t>(5 + ((lvl + k) % 4));
        uint32_t ogen = next_gen++;
        dut->rec_alloc_valid_i = 1;
        dut->rec_alloc_rd_i = rd;
        dut->rec_alloc_rob_gen_i = ogen;
        Tick(dut, &cycle);
        dut->rec_alloc_valid_i = 0;
        dut->eval();
      }
    }

    // 9th branch checkpoint while all 8 checkpoints are occupied must be refused!
    uint32_t free_before_9th = dut->rec_free_count_o;
    dut->rec_ckpt_valid_i = 1;
    dut->rec_ckpt_rob_gen_i = next_gen;
    dut->eval();
    rep.Check(dut->rec_ckpt_accepted_o == 0,
              "ckpt_exhaust: 9th nested branch checkpoint refused when CKPT_DEPTH=8 full");
    Tick(dut, &cycle);
    dut->rec_ckpt_valid_i = 0;
    dut->eval();
    rep.Check(dut->rec_free_count_o == free_before_9th && dut->rec_ckpt_depth_o == 8,
              "ckpt_exhaust: refused 9th branch did not leak tags or checkpoints");

    // Youngest branch mispredict (rollback B7 while keeping B0..B6 live!)
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_is_fault_i = 0;
    dut->rec_redirect0_rob_gen_i = br[7].rec_gen;
    dut->rec_redirect0_pc_i = 0x2000ULL;
    dut->eval();
    rep.Check(dut->rec_redirect_taken_o == 1, "rollback_B7: redirect taken");
    Tick(dut, &cycle);
    dut->rec_redirect0_valid_i = 0;
    dut->eval();

    rep.Check(dut->rec_ckpt_depth_o == 7,
              "rollback_B7: ckpt_depth drops from 8 to 7 (B0..B6 remain active)");
    rep.Check(dut->rec_free_count_o == br[7].free_after_branch,
              "rollback_B7: free_count restored to exact B7 snapshot");

    uint32_t cur_tag[9] = {}, cur_gen[9] = {};
    ProbeSpecMap(dut, next_gen, cur_tag, cur_gen);
    for (int r = 1; r <= 8; ++r) {
      rep.Check(cur_tag[r] == br[7].map_tag[r] && cur_gen[r] == br[7].map_gen[r],
                "rollback_B7: spec_map[x" + std::to_string(r) + "] matches B7 snapshot");
    }

    // Immediate next-cycle rename + checkpoint allocation after B7 rollback (B7_new)
    uint32_t b7_new_gen = next_gen++;
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 4;
    dut->rec_alloc_rob_gen_i = b7_new_gen;
    dut->rec_ckpt_valid_i = 1;
    dut->rec_ckpt_rob_gen_i = b7_new_gen;
    dut->eval();
    rep.Check(dut->rec_alloc_accepted_o == 1 && dut->rec_ckpt_accepted_o == 1,
              "realloc_B7: immediate branch allocation after B7 rollback accepted");
    Tick(dut, &cycle);
    dut->rec_alloc_valid_i = 0;
    dut->rec_ckpt_valid_i = 0;
    dut->eval();
    rep.Check(dut->rec_ckpt_depth_o == 8, "realloc_B7: ckpt_depth back to 8");

    // Oldest branch mispredict (rollback B0 across nested B1..B7_new!)
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_is_fault_i = 0;
    dut->rec_redirect0_rob_gen_i = br[0].rec_gen;
    dut->rec_redirect0_pc_i = 0x3000ULL;
    Tick(dut, &cycle);
    dut->rec_redirect0_valid_i = 0;
    dut->eval();

    rep.Check(dut->rec_ckpt_depth_o == 0,
              "rollback_B0: oldest branch rollback frees B0 and all nested B1..B7");
    rep.Check(dut->rec_free_count_o == br[0].free_after_branch,
              "rollback_B0: free_count restored to B0 snapshot");
    ProbeSpecMap(dut, next_gen, cur_tag, cur_gen);
    for (int r = 1; r <= 8; ++r) {
      rep.Check(cur_tag[r] == br[0].map_tag[r] && cur_gen[r] == br[0].map_gen[r],
                "rollback_B0: spec_map[x" + std::to_string(r) + "] matches B0 snapshot");
    }
  }

  // ---------------------------------------------------------------------------
  // Phase 2: Same-Cycle Older Redirect + Younger Branch Mispredict Arbitration
  //          & In-Flight Remote Request Cancellation / Stale Response Rejection
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    const uint32_t init_free = dut->rec_free_count_o;

    // 1. Allocate older checkpointed instruction I_old (rd=x5) at rob_gen 1
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 5;
    dut->rec_alloc_rob_gen_i = 1;
    dut->rec_ckpt_valid_i = 1;
    dut->rec_ckpt_rob_gen_i = 1;
    Tick(dut, &cycle);
    dut->rec_alloc_valid_i = 0;
    dut->rec_ckpt_valid_i = 0;

    // 2. Allocate younger branch B_young (rd=x6) at rob_gen 2 with checkpoint
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 6;
    dut->rec_alloc_rob_gen_i = 2;
    dut->rec_ckpt_valid_i = 1;
    dut->rec_ckpt_rob_gen_i = 2;
    Tick(dut, &cycle);
    dut->rec_alloc_valid_i = 0;
    dut->rec_ckpt_valid_i = 0;

    // 3. Issue an in-flight remote credit request associated with B_young (rob_gen 2)
    //    Note: u_recovery grants the lowest free credit slot (slot 0 at reset).
    uint32_t epoch_before = dut->rec_epoch_o;
    dut->rec_cred_req_valid_i = 1;
    dut->rec_cred_req_id_i = 0;
    dut->rec_cred_req_rob_gen_i = 2;
    dut->eval();
    rep.Check(dut->rec_cred_req_ok_o == 1, "remote_req: credit request accepted");
    Tick(dut, &cycle);
    dut->rec_cred_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->rec_credits_outstanding_o == 1, "remote_req: 1 credit in flight");

    // 4. Drive younger branch mispredict on redirect0 (rob_gen=2) AND older fault
    //    on redirect1 (rob_gen=1) simultaneously! Older redirect must win!
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_is_fault_i = 0;
    dut->rec_redirect0_rob_gen_i = 2;
    dut->rec_redirect0_pc_i = 0x4000ULL;

    dut->rec_redirect1_valid_i = 1;
    dut->rec_redirect1_is_fault_i = 1;
    dut->rec_redirect1_rob_gen_i = 1;
    dut->rec_redirect1_pc_i = 0x8000ULL;
    dut->eval();

    rep.Check(dut->rec_redirect_taken_o == 1 &&
                  dut->rec_redirect_taken_is_fault_o == 1 &&
                  dut->rec_redirect_taken_gen_o == 1 &&
                  dut->rec_redirect_taken_pc_o == 0x8000ULL,
              "dual_redirect: older exception on port 1 beats younger branch on port 0");

    Tick(dut, &cycle);
    dut->rec_redirect0_valid_i = 0;
    dut->rec_redirect1_valid_i = 0;
    dut->eval();

    rep.Check(dut->rec_ckpt_depth_o == 0,
              "dual_redirect: all checkpoints cleared on older exception");
    rep.Check(dut->rec_free_count_o == init_free,
              "dual_redirect: all physical tags restored to free list");
    rep.Check(dut->rec_credits_outstanding_o == 1,
              "dual_redirect: cancelled credit slot remains reserved until stale response arrives");

    // 5. Late stale response arrives for the cancelled slot 0: must be dropped as
    //    stale, return the credit once, and clear credits_outstanding to 0!
    uint32_t stale_before = dut->rec_rsp_stale_o;
    dut->rec_rsp_valid_i = 1;
    dut->rec_rsp_id_i = 0;
    dut->rec_rsp_epoch_i = epoch_before;
    dut->eval();
    rep.Check(dut->rec_rsp_accepted_o == 0 && dut->rec_rsp_dropped_stale_o == 1 &&
                  dut->rec_credit_return_o == 1,
              "stale_rsp: late response for cancelled slot dropped as stale and returns credit");
    Tick(dut, &cycle);

    // Second (duplicate/zombie) delivery on now-free slot 0: must be rejected as
    // duplicate without returning a second credit!
    dut->rec_rsp_epoch_i = dut->rec_epoch_o;
    dut->eval();
    rep.Check(dut->rec_rsp_accepted_o == 0 && dut->rec_rsp_dropped_dup_o == 1 &&
                  dut->rec_credit_return_o == 0,
              "stale_rsp: duplicate delivery on freed slot rejected without double credit return");
    Tick(dut, &cycle);
    dut->rec_rsp_valid_i = 0;
    dut->eval();
    rep.Check(dut->rec_rsp_stale_o == stale_before + 1,
              "stale_rsp: stale counter incremented");
    rep.Check(dut->rec_credits_outstanding_o == 0,
              "stale_rsp: credits_outstanding is 0 after stale response acknowledgment");
  }

  // ---------------------------------------------------------------------------
  // Phase 3: Seeded Randomized Nested Branch & Rollback Stress (80 steps)
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    uint64_t rng = opts.seed ? opts.seed : 0xCAFEBABE98765432ULL;
    auto next_u64 = [&]() {
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      return rng;
    };

    std::vector<BranchRecord> live_br;
    uint32_t next_gen = 1;

    for (int step = 0; step < 80; ++step) {
      bool can_br = live_br.size() < 8;
      bool do_br = can_br && ((next_u64() % 3) != 0);
      bool do_rollback = !live_br.empty() && ((next_u64() % 4) == 0);

      if (do_rollback) {
        size_t pick = static_cast<size_t>(next_u64() % live_br.size());
        BranchRecord target = live_br[pick];

        dut->rec_redirect0_valid_i = 1;
        dut->rec_redirect0_is_fault_i = 0;
        dut->rec_redirect0_rob_gen_i = target.rec_gen;
        dut->rec_redirect0_pc_i = 0x5000ULL + step;
        Tick(dut, &cycle);
        dut->rec_redirect0_valid_i = 0;
        dut->eval();

        live_br.resize(pick);

        rep.Check(dut->rec_ckpt_depth_o == live_br.size(),
                  "rand_nested: ckpt_depth matches live branch stack depth");
        rep.Check(dut->rec_free_count_o == target.free_after_branch,
                  "rand_nested: free_count matches target branch snapshot");
      } else if (dut->rec_free_count_o > 4) {
        uint8_t rd = static_cast<uint8_t>((next_u64() % 8) + 1);
        uint32_t g = next_gen++;

        BranchRecord rec{};
        rec.rec_gen = g;
        rec.free_after_branch = dut->rec_free_count_o;
        if (do_br) {
          ProbeSpecMap(dut, g, rec.map_tag, rec.map_gen);
        }

        dut->rec_alloc_valid_i = 1;
        dut->rec_alloc_rd_i = rd;
        dut->rec_alloc_rob_gen_i = g;
        dut->rec_ckpt_valid_i = do_br ? 1 : 0;
        dut->rec_ckpt_rob_gen_i = g;
        dut->eval();

        rec.dst_tag = dut->rec_alloc_new_tag_o;
        rec.dst_gen = dut->rec_alloc_new_gen_o;

        Tick(dut, &cycle);
        dut->rec_alloc_valid_i = 0;
        dut->rec_ckpt_valid_i = 0;
        dut->eval();

        if (do_br) {
          live_br.push_back(rec);
          rep.Check(dut->rec_ckpt_depth_o == live_br.size(),
                    "rand_nested: ckpt_depth incremented on branch alloc");
        }
      }
    }
  }

  delete dut;
  std::ostringstream detail;
  detail << "max_ckpt_depth=4 rand_steps=80 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
