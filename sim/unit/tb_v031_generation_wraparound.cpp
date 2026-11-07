// V-031: CASE=epoch.lease_generation_wraparound
//
// Verifies finite-width generation/epoch wraparound across:
//   1. mosaic_owner_fsm (7-bit owner_gen: 260 transitions > 2 full revolutions
//      0..127 -> 0..127 -> 0..4, proving the S_DRAIN barrier prevents an old
//      epoch's in-flight ops from surviving into a wrapped epoch).
//   2. mosaic_lease_alloc (7-bit per-slot generation embedded in grant_id:
//      260 grant/release/cancel cycles > 2 full revolutions, plus long-held
//      slot 0 across > 2 revolutions of slots 1..3, proving slot liveness
//      prevents same-slot ABA wraparound).
//   3. mosaic_recovery & mosaic_remote_link (8-bit redirect epoch: 512
//      redirects = 2 full revolutions across 255 -> 0 wraparound, proving
//      slot-liveness + ROB identity prevents wrapped-epoch ABA response
//      acceptance).
//   4. mosaic_rob + mosaic_wb_arbiter (ROB index & generation wraparound across
//      multiple ROB revolutions, including high-bit generation mismatch that
//      catches low-bit-only generation comparators).

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>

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
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;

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
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;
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
  // Phase 1: Owner FSM 7-bit Generation Wraparound (> 2 full revolutions =
  //          260 transitions across 0..127 -> 0..127 -> 0..4) with S_DRAIN
  //          barrier enforcement
  // ---------------------------------------------------------------------------
  {
    for (int step = 1; step <= 260; ++step) {
      uint32_t prev_gen = dut->owner_gen_o;
      uint32_t exp_next_gen = static_cast<uint32_t>(step & 0x7FU);
      uint32_t ctrl_seq = static_cast<uint32_t>(((step - 1) % 255) + 1);

      // Admit 1 in-flight credit item in old epoch before transition
      dut->owner_crd_new_i = 1;
      Tick(dut, &cycle);
      dut->owner_crd_new_i = 0;
      dut->eval();
      rep.Check(dut->owner_cnt_crd_o == 1,
                "owner_wrap: 1 credit in flight before transition");

      // Request epoch transition
      dut->owner_ctrl_valid_i = 1;
      dut->owner_ctrl_seq_i = ctrl_seq;
      Tick(dut, &cycle);
      dut->owner_ctrl_valid_i = 0;

      // Step into S_DRAIN; while cnt_crd == 1, owner MUST NOT publish next_gen
      // even if ack_valid is asserted!
      dut->owner_ack_valid_i = 1;
      Tick(dut, &cycle);
      Tick(dut, &cycle);
      rep.Check(dut->owner_gen_o == prev_gen && dut->owner_state_o == 2,
                "owner_wrap: S_DRAIN blocks epoch wraparound while old credit live");

      // Now drain the credit item
      dut->owner_crd_done_i = 1;
      Tick(dut, &cycle);
      dut->owner_crd_done_i = 0;

      // S_DRAIN -> S_ACK -> S_PUBLISH -> S_OWNED
      Tick(dut, &cycle);
      Tick(dut, &cycle);
      dut->owner_ack_valid_i = 0;
      Tick(dut, &cycle);

      rep.Check(dut->owner_gen_o == exp_next_gen && dut->owner_state_o == 0,
                "owner_wrap: published wrapped owner_gen " + std::to_string(exp_next_gen));
    }
    rep.Check(dut->owner_publish_count_o == 260,
              "owner_wrap: completed 260 full drain-and-publish transitions (> 2 revolutions)");
  }

  // ---------------------------------------------------------------------------
  // Phase 2: Lease Allocator 7-bit Slot Generation Wraparound (> 2 revolutions
  //          = 260 grant/release cycles) + Long-Held Slot 0 Immunity Against
  //          ABA Wraparound
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // 2a. Hold slot 0 continuously (mask = 0x1: ALU pool) while cycling another
    //     slot (mask = 0x2: MD pool) through 260 revolutions!
    dut->lease_req_valid_i = 0x1;
    dut->lease_req_mask_i = 0x1;  // requester 0 requests pool 0 (ALU)
    dut->eval();
    uint32_t held_id = dut->lease_grant_id0_o;
    rep.Check((dut->lease_req_ready_o & 0x1) == 0x1 && dut->lease_live_count_o == 0,
              "lease_wrap: requester 0 ready for initial grant");
    Tick(dut, &cycle);
    dut->lease_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->lease_live_count_o == 1, "lease_wrap: slot 0 held live");

    // Cycle 260 grant+release/cancel pairs on pool 1 (mask = 0x2) while held_id
    // stays active: held_id must NEVER be re-granted!
    for (int k = 0; k < 260; ++k) {
      dut->lease_req_valid_i = 0x1;
      dut->lease_req_mask_i = 0x2;  // pool 1 (MD)
      dut->eval();
      uint32_t gid = dut->lease_grant_id0_o;
      rep.Check((dut->lease_req_ready_o & 0x1) == 0x1 && gid != held_id,
                "lease_wrap: held lease id never re-granted during 260 revolutions");
      Tick(dut, &cycle);
      dut->lease_req_valid_i = 0;

      // Alternate between release and cancel
      if ((k & 1) == 0) {
        dut->lease_rel_valid_i = 1;
        dut->lease_rel_id_i = gid;
        dut->eval();
        rep.Check(dut->lease_rel_ok_o == 1 && dut->lease_rel_stale_o == 0,
                  "lease_wrap: release of active lease ok");
        Tick(dut, &cycle);
        dut->lease_rel_valid_i = 0;
      } else {
        dut->lease_can_valid_i = 1;
        dut->lease_can_id_i = gid;
        dut->eval();
        rep.Check(dut->lease_can_ok_o == 1 && dut->lease_can_stale_o == 0,
                  "lease_wrap: cancel of active lease ok");
        Tick(dut, &cycle);
        dut->lease_can_valid_i = 0;
      }
      dut->eval();
      rep.Check(dut->lease_live_count_o == 1,
                "lease_wrap: held slot 0 remains the sole live lease");
    }

    // Attempt stale release on held slot 0 with a flipped generation bit in rel_id
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = held_id ^ (1u << 4);
    dut->eval();
    rep.Check(dut->lease_rel_stale_o == 1 && dut->lease_rel_ok_o == 0,
              "lease_wrap: wrong-gen release on held slot 0 rejected as stale");
    Tick(dut, &cycle);

    // Legitimately release held slot 0 with exact held_id
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = held_id;
    dut->eval();
    rep.Check(dut->lease_rel_ok_o == 1 && dut->lease_rel_stale_o == 0,
              "lease_wrap: legitimate release of long-held slot 0 accepted");
    Tick(dut, &cycle);
    dut->lease_rel_valid_i = 0;
    dut->eval();
    rep.Check(dut->lease_live_count_o == 0 && dut->lease_occ_o == 0,
              "lease_wrap: all lease credits and pools conserved after long-held release");
  }

  // ---------------------------------------------------------------------------
  // Phase 3: Recovery Redirect Epoch Wraparound (512 redirects >= 2 full
  //          revolutions) & Remote Link Slot Liveness Across Wraparound
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Issue a remote credit request in epoch 0 on slot id=0 (rob_gen=2)
    dut->rec_cred_req_valid_i = 1;
    dut->rec_cred_req_id_i = 0;
    dut->rec_cred_req_rob_gen_i = 2;

    dut->rlink_req_valid_i = 1;
    dut->rlink_req_rob_index_i = 4;
    dut->rlink_req_rob_gen_i = 1;
    dut->rlink_req_uop_index_i = 0;
    dut->rlink_req_dst_tag_i = 32;
    dut->rlink_req_dst_gen_i = 1;
    Tick(dut, &cycle);
    dut->rec_cred_req_valid_i = 0;
    dut->rlink_req_valid_i = 0;
    dut->eval();

    rep.Check(dut->rec_credits_outstanding_o == 1 && dut->rlink_outstanding_o == 1,
              "rec_wrap: 1 remote request in flight at epoch 0");

    // Step 512 checkpoint + redirect pairs so rec_epoch_o wraps >= 2 full
    // revolutions back to 0! On the first redirect (r == 0), flush u_rlink and
    // acknowledge the cancelled credit in u_recovery.
    for (int r = 0; r < 512; ++r) {
      uint32_t cgen = static_cast<uint32_t>(r + 1);
      dut->rec_ckpt_valid_i = 1;
      dut->rec_ckpt_rob_gen_i = cgen;
      Tick(dut, &cycle);
      dut->rec_ckpt_valid_i = 0;

      dut->rec_redirect0_valid_i = 1;
      dut->rec_redirect0_is_fault_i = 1;
      dut->rec_redirect0_rob_gen_i = cgen;
      if (r == 0) {
        dut->rlink_flush_valid_i = 1;
      }
      Tick(dut, &cycle);
      dut->rec_redirect0_valid_i = 0;
      dut->rlink_flush_valid_i = 0;

      if (r == 0) {
        // Acknowledge the cancelled epoch-0 credit slot 0 so the slot returns
        // to free before epoch wraps all the way around to 0!
        dut->rec_rsp_valid_i = 1;
        dut->rec_rsp_id_i = 0;
        dut->rec_rsp_epoch_i = 0;
        dut->eval();
        rep.Check(dut->rec_rsp_dropped_stale_o == 1 && dut->rec_credit_return_o == 1,
                  "rec_wrap: initial cancelled credit returned once");
        Tick(dut, &cycle);
        dut->rec_rsp_valid_i = 0;
      }
    }
    dut->eval();

    rep.Check(dut->rec_epoch_o == 0,
              "rec_wrap: rec_epoch_o wrapped cleanly back to 0 after 512 redirects");
    rep.Check(dut->rec_credits_outstanding_o == 0 && dut->rlink_outstanding_o == 0,
              "rec_wrap: credits_outstanding==0 and rlink_outstanding==0 after wraparound");

    // Inject a zombie response from epoch 0 after rec_epoch_o has wrapped back
    // to 0! Even though rsp_epoch == 0 == rec_epoch_o, both u_recovery and
    // u_rlink MUST reject it because slot 0 is no longer live!
    uint32_t rlink_stale_before = dut->rlink_stale_rsp_ctr_o;

    dut->rec_rsp_valid_i = 1;
    dut->rec_rsp_id_i = 0;
    dut->rec_rsp_epoch_i = 0;

    dut->rlink_rem_rsp_valid_i = 1;
    dut->rlink_rem_rsp_lid_i = 0;
    dut->rlink_rem_rsp_rob_index_i = 4;
    dut->rlink_rem_rsp_rob_gen_i = 1;
    dut->rlink_rem_rsp_uop_index_i = 0;
    dut->rlink_rem_rsp_dst_tag_i = 32;
    dut->rlink_rem_rsp_dst_gen_i = 1;
    dut->rlink_rem_rsp_val_i = 0xBADCAFE0ULL;
    dut->eval();

    rep.Check(dut->rec_rsp_accepted_o == 0 && dut->rec_rsp_dropped_dup_o == 1 &&
                  dut->rec_credit_return_o == 0,
              "rec_wrap: wrapped-epoch zombie response rejected by u_recovery without credit return");
    rep.Check(dut->rlink_rsp_valid_o == 0,
              "rec_wrap: wrapped-epoch zombie response rejected by u_rlink");

    Tick(dut, &cycle);
    dut->rec_rsp_valid_i = 0;
    dut->rlink_rem_rsp_valid_i = 0;
    dut->eval();

    rep.Check(dut->rlink_stale_rsp_ctr_o == rlink_stale_before + 1,
              "rec_wrap: u_rlink stale counter incremented on wrapped-epoch zombie");
  }

  // ---------------------------------------------------------------------------
  // Phase 4: ROB Index & Generation Wraparound (> 2 full revolutions of 7-bit
  //          rob_gen = 260 flushes + 192 wrap allocations) + High-Bit Gen Check
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // 4a. Wrap rob_gen_counter through 260 flushes (> 2 revolutions of 7-bit RGEN_W)
    for (int f = 0; f < 260; ++f) {
      dut->rob_flush_valid_i = 1;
      Tick(dut, &cycle);
    }
    dut->rob_flush_valid_i = 0;
    dut->eval();

    // 4b. Advance ROB index through 3 full revolutions (3 * 64 = 192 entries)
    for (int i = 0; i < 192; ++i) {
      dut->rob_alloc_valid0_i = 1;
      dut->rob_alloc_num_uops0_i = 1;
      dut->rob_alloc_tag0_i = 0;
      dut->eval();
      uint32_t idx = dut->rob_alloc_index0_o;
      uint32_t gen = dut->rob_alloc_gen0_o;
      Tick(dut, &cycle);
      dut->rob_alloc_valid0_i = 0;

      // Complete via WB source 1 (with x0=1)
      dut->wb_valid_i[1] = 1;
      dut->wb_rob_index_i[1] = idx;
      dut->wb_rob_gen_i[1] = gen;
      dut->wb_x0_i[1] = 1;
      Tick(dut, &cycle);
      dut->wb_valid_i[1] = 0;
      Tick(dut, &cycle);

      rep.Check(dut->rob_head_complete0_o == 1, "rob_wrap: head complete");
      dut->rob_retire_req0_i = 1;
      Tick(dut, &cycle);
      dut->rob_retire_req0_i = 0;
    }

    // Allocate one live entry and test high-bit rob_gen mismatch (live_gen ^ 0x40)
    dut->rob_alloc_valid0_i = 1;
    dut->rob_alloc_num_uops0_i = 1;
    dut->rob_alloc_tag0_i = 0;
    dut->eval();
    uint32_t live_idx = dut->rob_alloc_index0_o;
    uint32_t live_gen = dut->rob_alloc_gen0_o;
    Tick(dut, &cycle);
    dut->rob_alloc_valid0_i = 0;
    dut->eval();

    uint32_t rob_stale_before = dut->wb_rob_stale_ctr_o;
    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = live_idx;
    dut->wb_rob_gen_i[1] = live_gen ^ 0x40U;
    dut->wb_x0_i[1] = 1;
    Tick(dut, &cycle);
    dut->wb_valid_i[1] = 0;
    Tick(dut, &cycle);

    rep.Check(dut->wb_rob_stale_ctr_o == rob_stale_before + 1 &&
                  dut->rob_head_complete0_o == 0,
              "rob_wrap: high-bit generation mismatch rejected as stale");
  }

  delete dut;
  std::ostringstream detail;
  detail << "owner_wraps=260 lease_wraps=260 rec_wraps=512 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
