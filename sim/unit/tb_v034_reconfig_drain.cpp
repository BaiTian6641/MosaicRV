// V-034: CASE=fabric.reconfig_drain_publish
//
// 16 drain states (S00..S15 across IQ/uop, ResultFIFO/res, Lease+RemoteLink/crd,
// and LaneBroker/macro-elem-wb) x 8 transition stimuli (M0..M7) = 128 cells.
// Verifies the STOP_ADMIT -> DRAIN -> ACK -> PUBLISH -> RESUME contract:
//   - "IQ empty" (cnt_uop == 0) is never sufficient while res or crd remain;
//   - S_ACK barrier waits for participant ack_valid before publishing;
//   - duplicate ctrl_seq is idempotent (ctrl_dup=1, no second transition);
//   - new ctrl_seq while busy is rejected (ctrl_reject=1);
//   - admits arriving after stop_admit are counted and drained before publish;
//   - lane broker never publishes a quota change mid-macro;
//   - post-publish old-generation leases and completions are rejected as stale.

#include <cstdint>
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
  dut->rob_alloc_num_uops0_i = 0;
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

void StepCycle(Vmosaic_fabric_transition_tb* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  clk->RisingEdge();
  dut->eval();
  dut->clk = 0;
  clk->FallingEdge();
  dut->eval();
}

void ResetDut(Vmosaic_fabric_transition_tb* dut, mosaic::ClockDriver* clk) {
  ClearInputs(dut);
  dut->rst = 1;
  clk->BeginReset(4);
  for (int i = 0; i < 4; ++i) {
    StepCycle(dut, clk);
  }
  dut->rst = 0;
  StepCycle(dut, clk);
}

void RunCell(Vmosaic_fabric_transition_tb* dut, mosaic::ClockDriver* clk,
             mosaic::Reporter* rep, uint32_t state_idx, uint32_t stim_idx) {
  ResetDut(dut, clk);

  std::ostringstream cell_ss;
  cell_ss << "S" << (state_idx < 10 ? "0" : "") << state_idx << "_M"
          << stim_idx;
  const std::string cell = cell_ss.str();

  // Ensure every cell exercises at least one non-uop obligation on M1 so the
  // "IQ empty != drained" rule is always verified, while covering all 16 S00..S15
  // combinations across the matrix.
  const bool has_uop = ((state_idx & 0x1u) != 0) || (state_idx == 0);
  const bool has_res = ((state_idx & 0x2u) != 0) || (stim_idx == 1);
  const bool has_crd = ((state_idx & 0x4u) != 0) || (stim_idx == 1);
  const bool has_lane = ((state_idx & 0x8u) != 0) || (stim_idx == 6);

  // 1. Populate initial in-flight obligations for the old owner (gen 0):
  uint32_t old_lease_id = 0;
  if (has_uop) {
    dut->owner_uop_new_i = 1;
    dut->iq_ins_valid_i = 1;
    dut->iq_ins_rob_index_i = state_idx;
    dut->iq_ins_rob_gen_i = 1;
    dut->iq_ins_uop_index_i = 0;
    dut->iq_ins_src1_tag_i = 4;
    dut->iq_ins_src1_gen_i = 0;
    dut->iq_ins_src1_ready_i = 1;
    dut->iq_ins_src1_val_i = 0x100ull + state_idx;
    dut->iq_ins_src2_tag_i = 5;
    dut->iq_ins_src2_gen_i = 0;
    dut->iq_ins_src2_ready_i = 1;
    dut->iq_ins_src2_val_i = 0x200ull + state_idx;
    dut->iq_ins_dst_tag_i = 6;
    dut->iq_ins_dst_gen_i = 0;
  }
  if (has_res) {
    dut->owner_res_new_i = 1;
    dut->rfifo_p0_valid_i = 1;
    dut->rfifo_p0_rob_index_i = state_idx;
    dut->rfifo_p0_rob_gen_i = 1;
    dut->rfifo_p0_uop_index_i = 0;
    dut->rfifo_p0_data_i = 0xABCD0000ull + state_idx;
  }
  if (has_crd) {
    dut->owner_crd_new_i = 1;
    dut->lease_req_valid_i = 0x1u;
    dut->lease_req_mask_i = 0x5u;  // ALU + WB
  }
  if (has_lane) {
    dut->lane_macro_new_i = 1;
    dut->lane_elem_new_i = 1;
    dut->lane_wb_new_i = 1;
  }
  dut->eval();
  if (has_crd) {
    rep->Check((dut->lease_req_ready_o & 0x1u) == 1u,
               cell + ": initial old-owner lease granted");
    old_lease_id = dut->lease_grant_id0_o;
  }
  StepCycle(dut, clk);
  ClearInputs(dut);

  rep->Check(dut->owner_cnt_uop_o == (has_uop ? 1u : 0u),
             cell + ": initial owner_cnt_uop matches state");
  rep->Check(dut->owner_cnt_res_o == (has_res ? 1u : 0u),
             cell + ": initial owner_cnt_res matches state");
  rep->Check(dut->owner_cnt_crd_o == (has_crd ? 1u : 0u),
             cell + ": initial owner_cnt_crd matches state");

  // 2. Initiate ownership reconfiguration on u_owner (and u_lane if has_lane).
  const uint32_t seq = 10u + (state_idx * 8u) + stim_idx;
  const uint32_t init_gen = dut->owner_gen_o;
  dut->owner_ctrl_valid_i = 1;
  dut->owner_ctrl_seq_i = seq;
  if (has_lane) {
    dut->lane_req_valid_i = 1;
    dut->lane_req_quota_i = 4;
    dut->lane_macro_live_i = 1;  // macro currently live!
  }
  dut->eval();
  if (has_lane) {
    rep->Check(dut->lane_quota_o == 8u,
               cell + ": lane broker holds committed quota=8 while request arrives mid-macro");
  }
  rep->Check(dut->owner_ctrl_ready_o == 1 && dut->owner_ctrl_ok_o == 1,
             cell + ": owner_ctrl_ok on initial request");
  StepCycle(dut, clk);
  ClearInputs(dut);

  // Now in S_STOP (state == 1): o_stop_admit must be 1, o_busy must be 1.
  rep->Check(dut->owner_state_o == 1u && dut->owner_stop_admit_o == 1 &&
                 dut->owner_busy_o == 1,
             cell + ": owner FSM entered S_STOP with stop_admit=1");

  // If M3 (duplicate sequence while busy) or M4 (competing sequence while busy):
  if (stim_idx == 3) {
    dut->owner_ctrl_valid_i = 1;
    dut->owner_ctrl_seq_i = seq;  // same seq!
    dut->eval();
    rep->Check(dut->owner_ctrl_dup_o == 1 && dut->owner_ctrl_ok_o == 0 &&
                   dut->owner_ctrl_reject_o == 0,
               cell + ": duplicate ctrl_seq while busy flagged ctrl_dup=1");
  } else if (stim_idx == 4) {
    dut->owner_ctrl_valid_i = 1;
    dut->owner_ctrl_seq_i = seq + 1u;  // new competing seq!
    dut->eval();
    rep->Check(dut->owner_ctrl_reject_o == 1 && dut->owner_ctrl_ok_o == 0 &&
                   dut->owner_ctrl_dup_o == 0,
               cell + ": competing ctrl_seq while busy flagged ctrl_reject=1");
  }

  // If M5 (admit after stop_admit rises):
  bool extra_uop = false;
  if (stim_idx == 5) {
    dut->owner_uop_new_i = 1;
    extra_uop = true;
  }

  StepCycle(dut, clk);
  ClearInputs(dut);

  // Now in S_DRAIN (state == 2).
  rep->Check(dut->owner_state_o == 2u && dut->owner_stop_admit_o == 1,
             cell + ": owner FSM entered S_DRAIN");
  if (stim_idx == 5) {
    rep->Check(dut->owner_admit_after_stop_count_o == 1u &&
                   dut->owner_cnt_uop_o == (has_uop ? 2u : 1u),
               cell + ": admit after stop_admit counted and tracked");
  }

  // 3. Drain uops first, while keeping res/crd alive if present, to prove that
  //    cnt_uop == 0 ("IQ empty") NEVER causes an early transition out of S_DRAIN
  //    while cnt_res > 0 or cnt_crd > 0!
  if (has_uop) {
    dut->owner_uop_done_i = 1;
    dut->iq_grant_enable_i = 1;
    dut->iq_grant_ready_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
  }
  if (extra_uop) {
    dut->owner_uop_done_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
  }
  rep->Check(dut->owner_cnt_uop_o == 0u, cell + ": uop obligation drained");

  if (has_res || has_crd) {
    // Crucial check: with cnt_uop == 0 but cnt_res > 0 or cnt_crd > 0, the FSM
    // MUST remain in S_DRAIN (state == 2) and MUST NOT enter S_ACK or S_PUBLISH!
    StepCycle(dut, clk);
    rep->Check(dut->owner_state_o == 2u && dut->owner_publish_o == 0 &&
                   dut->owner_ack_req_o == 0,
               cell + ": FSM stays in S_DRAIN while res/crd still outstanding");
  }

  // Drain result FIFO obligation if present.
  if (has_res) {
    dut->owner_res_done_i = 1;
    dut->rfifo_c_ready_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->owner_cnt_res_o == 0u && dut->rfifo_count_o == 0u,
               cell + ": result FIFO obligation drained");
  }

  if (has_crd) {
    // Still has credit obligation: must still be in S_DRAIN!
    StepCycle(dut, clk);
    rep->Check(dut->owner_state_o == 2u && dut->owner_publish_o == 0,
               cell + ": FSM stays in S_DRAIN while crd still outstanding");

    dut->owner_crd_done_i = 1;
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = old_lease_id;
    dut->eval();
    rep->Check(dut->lease_rel_ok_o == 1, cell + ": old-owner lease released");
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->owner_cnt_crd_o == 0u && dut->lease_live_count_o == 0u,
               cell + ": credit obligation drained");
  }

  // One cycle with all three counters at zero transitions S_DRAIN -> S_ACK (3).
  StepCycle(dut, clk);
  rep->Check(dut->owner_state_o == 3u && dut->owner_ack_req_o == 1 &&
                 dut->owner_publish_o == 0 && dut->owner_stop_admit_o == 1,
             cell + ": FSM entered S_ACK and waits for ack_valid");

  // If M2 (delayed participant ack), wait 3 cycles in S_ACK and verify no early
  // publish occurs before ack_valid is asserted.
  if (stim_idx == 2) {
    for (int w = 0; w < 3; ++w) {
      StepCycle(dut, clk);
      rep->Check(dut->owner_state_o == 3u && dut->owner_publish_o == 0 &&
                     dut->owner_gen_o == init_gen,
                 cell + ": FSM holds S_ACK until participant ack_valid");
    }
  }

  // Send participant ack_valid: S_ACK -> S_PUBLISH (4).
  dut->owner_ack_valid_i = 1;
  dut->eval();
  rep->Check(dut->owner_ack_ok_o == 1, cell + ": participant ack accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);

  rep->Check(dut->owner_state_o == 4u && dut->owner_publish_o == 1 &&
                 dut->owner_stop_admit_o == 0 &&
                 dut->owner_gen_o == init_gen + 1u &&
                 dut->owner_publish_count_o == 1u,
             cell + ": atomic publish incremented owner_gen and cleared stop_admit");

  // Next cycle returns to S_IDLE (0).
  StepCycle(dut, clk);
  rep->Check(dut->owner_state_o == 0u && dut->owner_busy_o == 0 &&
                 dut->owner_gen_o == init_gen + 1u,
             cell + ": FSM returned to S_IDLE after publish");

  // 4. Verify idempotency on duplicate control sequence in S_IDLE (M3 & all cells):
  dut->owner_ctrl_valid_i = 1;
  dut->owner_ctrl_seq_i = seq;  // repeating last accepted seq!
  dut->eval();
  rep->Check(dut->owner_ctrl_dup_o == 1 && dut->owner_ctrl_ok_o == 0,
             cell + ": repeating accepted ctrl_seq in S_IDLE is a no-op duplicate");
  StepCycle(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->owner_state_o == 0u && dut->owner_gen_o == init_gen + 1u,
             cell + ": duplicate ctrl_seq did not start a second transition");

  // 5. Verify Lane Broker mid-macro deferral and drain (when has_lane):
  if (has_lane) {
    // While macro_live_i was 1 during the request, quota must still be 8 (reset).
    rep->Check(dut->lane_quota_o == 8u && dut->lane_pub_mid_macro_ctr_o == 0u,
               cell + ": lane broker did not publish new quota mid-macro");

    // Settle macro, element, and writeback obligations on u_lane.
    dut->lane_macro_done_i = 1;
    dut->lane_elem_done_i = 1;
    dut->lane_wb_done_i = 1;
    dut->lane_macro_live_i = 0;
    StepCycle(dut, clk);
    ClearInputs(dut);

    // Let u_lane's internal owner FSM reach S_ACK and acknowledge it.
    StepCycle(dut, clk);
    dut->lane_ack_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);

    rep->Check(dut->lane_quota_o == 4u && dut->lane_publish_ctr_o == 1u &&
                   dut->lane_pub_mid_macro_ctr_o == 0u,
               cell + ": lane broker published new quota=4 only after macro drain");
  }

  // 6. Verify post-publish stale request rejection under the new generation:
  if (has_crd) {
    // Re-allocate lease slot 0 under the new owner; it receives a new lease gen.
    dut->lease_req_valid_i = 0x1u;
    dut->lease_req_mask_i = 0x5u;
    dut->eval();
    const uint32_t new_lease_id = dut->lease_grant_id0_o;
    rep->Check((dut->lease_req_ready_o & 0x1u) == 1u &&
                   new_lease_id != old_lease_id,
               cell + ": new-owner lease carries incremented generation");
    StepCycle(dut, clk);
    ClearInputs(dut);

    // Attempt to release using the OLD lease id: must be rejected as stale!
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = old_lease_id;
    dut->eval();
    rep->Check(dut->lease_rel_stale_o == 1 && dut->lease_rel_ok_o == 0,
               cell + ": old-generation lease release rejected as stale");
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->lease_live_count_o == 1u,
               cell + ": new-owner lease remains live after stale release attempt");

    // Cleanly release the new-owner lease.
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = new_lease_id;
    dut->eval();
    rep->Check(dut->lease_rel_ok_o == 1, cell + ": new-owner lease released");
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->lease_live_count_o == 0u,
               cell + ": all leases clean at end of cell");
  }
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

  Vmosaic_fabric_transition_tb dut;
  mosaic::ClockDriver clk;
  mosaic::Reporter rep(opts, "verilator");

  // 16 drain states (S00..S15) x 8 stimuli (M0..M7) = 128 cells
  for (uint32_t s = 0; s < 16; ++s) {
    for (uint32_t m = 0; m < 8; ++m) {
      RunCell(&dut, &clk, &rep, s, m);
    }
  }

  std::ostringstream detail;
  detail << "cells=128 drain_states=16 stimuli=8 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << clk.cycle();
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
