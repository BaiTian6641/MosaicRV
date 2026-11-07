// V-029: CASE=fabric.stale_completion_rollback
//
// 32 named rollback points x 4 delay permutations = 128 cells across ALU,
// LOAD, DIV, and REMOTE_VEC completions delayed past branch kill, new owner
// lease, and physical tag reuse. Verifies that late/stale completions never
// write the PRF, never mark ready-table state for the new tag incarnation,
// never wake an IQ consumer waiting on the new generation, never corrupt ROB
// completion masks, and return all speculative/link/lease credits cleanly.

#include <cstdint>
#include <cstring>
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

uint64_t ReadPrfTag(Vmosaic_fabric_transition_tb* dut, uint32_t tag,
                    uint32_t gen, bool* valid_out, bool* mismatch_out,
                    bool* never_written_out) {
  const uint32_t bank = tag % 4u;
  dut->prf_rd_valid_i = (1u << bank);
  dut->prf_rd_tag0_i = tag;
  dut->prf_rd_tag1_i = tag;
  dut->prf_rd_tag2_i = tag;
  dut->prf_rd_tag3_i = tag;
  dut->prf_rd_gen0_i = gen;
  dut->prf_rd_gen1_i = gen;
  dut->prf_rd_gen2_i = gen;
  dut->prf_rd_gen3_i = gen;
  dut->eval();

  *valid_out = ((dut->prf_rsp_valid_o >> bank) & 1u) != 0;
  *mismatch_out = ((dut->prf_rsp_gen_mismatch_o >> bank) & 1u) != 0;
  *never_written_out = ((dut->prf_rsp_never_written_o >> bank) & 1u) != 0;
  uint64_t data = 0;
  switch (bank) {
    case 0: data = dut->prf_rsp_data0_o; break;
    case 1: data = dut->prf_rsp_data1_o; break;
    case 2: data = dut->prf_rsp_data2_o; break;
    case 3: data = dut->prf_rsp_data3_o; break;
  }
  dut->prf_rd_valid_i = 0;
  dut->eval();
  return data;
}

void RunCell(Vmosaic_fabric_transition_tb* dut, mosaic::ClockDriver* clk,
             mosaic::Reporter* rep, uint32_t rp, uint32_t delay_perm) {
  ResetDut(dut, clk);

  std::ostringstream cell_ss;
  cell_ss << "RP" << (rp < 10 ? "0" : "") << rp << "_D" << delay_perm;
  const std::string cell = cell_ss.str();

  const uint32_t prod_src = rp % 4u;  // 0=ALU, 1=LOAD, 2=DIV, 3=REMOTE_VEC
  const uint32_t regime = rp / 8u;    // 0..3 rollback/reuse/reconfig regime
  const uint32_t arch_rd = 1u + (rp % 15u);

  // Prime the 64 non-architectural physical tags (32..95) through one
  // allocate+free epoch so every free tag has gen_valid=1, old_tag_gen=0, and
  // alloc_ptr wraps back to 32 before the branch checkpoint is taken.
  // The first 4 allocations also push checkpoints (ckpt_push=1 ->
  // alloc_needs_journal=0) so j_len is 60 < 64 after the full 64-tag wrap.
  uint32_t alloc_rob_seq = 1u;
  for (uint32_t i = 0; i < 64u; ++i) {
    const uint32_t seq_now = alloc_rob_seq++;
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 1u + (i % 15u);
    dut->rec_alloc_rob_gen_i = seq_now;
    dut->rec_ckpt_valid_i = (i < 4u) ? 1 : 0;
    dut->rec_ckpt_rob_gen_i = seq_now;
    dut->eval();
    const uint32_t t = dut->rec_alloc_new_tag_o;
    const uint32_t g = dut->rec_alloc_new_gen_o;
    StepCycle(dut, clk);
    ClearInputs(dut);

    dut->rec_free_valid_i = 1;
    dut->rec_free_tag_i = t;
    dut->rec_free_gen_i = g;
    StepCycle(dut, clk);
    ClearInputs(dut);
  }
  const uint32_t old_tag_gen = 0u;

  // 1. Take a branch checkpoint at rob_gen = alloc_rob_seq + rp.
  const uint32_t br_rob_gen = alloc_rob_seq + rp;
  dut->rec_ckpt_valid_i = 1;
  dut->rec_ckpt_rob_gen_i = br_rob_gen;
  dut->eval();
  rep->Check(dut->rec_ckpt_accepted_o == 1,
             cell + ": branch checkpoint accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);

  // 2. Allocate speculative producer instruction in recovery, ROB, lease, and
  //    (when REMOTE_VEC) remote_link.
  const uint32_t spec_rob_gen_order = br_rob_gen + 1u;
  const uint32_t cred_slot = 0u;  // lowest free credit slot in u_recovery
  dut->rec_alloc_valid_i = 1;
  dut->rec_alloc_rd_i = arch_rd;
  dut->rec_alloc_rob_gen_i = spec_rob_gen_order;

  dut->rob_alloc_valid0_i = 1;
  dut->rob_alloc_tag0_i = 32u + (rp % 32u);
  dut->rob_alloc_pc0_i = 0x80001000ull + (rp * 4u);
  dut->rob_alloc_num_uops0_i = 1;

  dut->rec_cred_req_valid_i = 1;
  dut->rec_cred_req_id_i = cred_slot;
  dut->rec_cred_req_rob_gen_i = spec_rob_gen_order;

  // Request an atomic lease (ALU+WB=0b0101 or MD+WB=0b0110 or ALU+WB+NET=0b1101)
  const uint32_t lease_mask =
      (prod_src == 2) ? 0x6u : ((prod_src == 3) ? 0xDu : 0x5u);
  dut->lease_req_valid_i = 0x1u;
  dut->lease_req_mask_i = lease_mask;

  dut->eval();
  rep->Check(dut->rec_alloc_accepted_o == 1 && dut->rec_alloc_new_valid_o == 1,
             cell + ": speculative tag allocated");
  rep->Check(dut->rob_alloc_ok0_o == 1, cell + ": speculative ROB allocated");
  rep->Check(dut->rec_cred_req_ok_o == 1,
             cell + ": speculative credit reserved");
  rep->Check((dut->lease_req_ready_o & 0x1u) == 1u,
             cell + ": speculative lease granted");

  const uint32_t old_tag = dut->rec_alloc_new_tag_o;
  const uint32_t old_rob_idx = dut->rob_alloc_index0_o;
  const uint32_t old_rob_gen = dut->rob_alloc_gen0_o;
  const uint32_t old_lease_id = dut->lease_grant_id0_o;
  const uint32_t old_epoch = dut->rec_epoch_o;

  StepCycle(dut, clk);
  ClearInputs(dut);

  // If producer is REMOTE_VEC (or paired remote), issue a remote link request
  // and let it reach the far end before rollback.
  uint32_t rlink_lid = 0;
  if (prod_src == 3 || (rp % 2u == 1u)) {
    dut->rlink_req_valid_i = 1;
    dut->rlink_req_rob_index_i = old_rob_idx;
    dut->rlink_req_rob_gen_i = old_rob_gen;
    dut->rlink_req_uop_index_i = 0;
    dut->rlink_req_dst_tag_i = old_tag;
    dut->rlink_req_dst_gen_i = old_tag_gen;
    dut->rlink_req_s1_i = 0x11110000ull + rp;
    dut->rlink_req_s2_i = 0x22220000ull + rp;
    dut->eval();
    rep->Check(dut->rlink_req_ready_o == 1,
               cell + ": remote link request accepted");
    StepCycle(dut, clk);
    ClearInputs(dut);

    // Advance link pipeline until rem_req_valid_o rises.
    for (int c = 0; c < 6; ++c) {
      if (dut->rlink_rem_req_valid_o) {
        rlink_lid = dut->rlink_rem_req_lid_o;
        break;
      }
      StepCycle(dut, clk);
    }
    rep->Check(dut->rlink_outstanding_o == 1,
               cell + ": remote link tracks 1 in-flight credit");
  }

  // 3. Trigger branch rollback / redirect, ROB flush, lease cancel, and remote
  //    link kill.
  dut->rec_redirect0_valid_i = 1;
  dut->rec_redirect0_rob_gen_i = br_rob_gen;
  dut->rec_redirect0_pc_i = 0x80002000ull + (rp * 8u);
  dut->rob_flush_valid_i = 1;
  dut->lease_can_valid_i = 1;
  dut->lease_can_id_i = old_lease_id;
  if (prod_src == 3 || (rp % 2u == 1u)) {
    dut->rlink_kill_valid_i = 1;
    dut->rlink_kill_rob_index_i = old_rob_idx;
    dut->rlink_kill_rob_gen_i = old_rob_gen;
    dut->rlink_kill_uop_index_i = 0;
  }
  dut->eval();
  rep->Check(dut->rec_redirect_taken_o == 1 && dut->rec_squash_o == 1,
             cell + ": rollback squash taken");
  rep->Check(dut->lease_can_ok_o == 1, cell + ": cancelled lease accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);

  rep->Check(dut->lease_live_count_o == 0 && dut->lease_occ_o == 0,
             cell + ": cancelled lease freed all resources without leak");
  if (prod_src == 3 || (rp % 2u == 1u)) {
    rep->Check(dut->rlink_outstanding_o == 0 && dut->rlink_killed_ctr_o == 1,
               cell + ": remote link freed credit on kill");
  }

  // 4. If regime >= 2, also execute a full ownership transition
  //    (STOP_ADMIT -> DRAIN -> ACK -> PUBLISH -> RESUME) before new owner
  //    re-allocates the tag.
  if (regime >= 2) {
    const uint32_t gen_before = dut->owner_gen_o;
    dut->owner_ctrl_valid_i = 1;
    dut->owner_ctrl_seq_i = 1u + rp;
    dut->eval();
    rep->Check(dut->owner_ctrl_ok_o == 1,
               cell + ": owner FSM accepted reconfig control");
    StepCycle(dut, clk);
    ClearInputs(dut);

    // S_STOP -> S_DRAIN -> S_ACK
    StepCycle(dut, clk);
    StepCycle(dut, clk);
    rep->Check(dut->owner_ack_req_o == 1, cell + ": owner FSM requests ACK");
    dut->owner_ack_valid_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->owner_publish_o == 1 &&
                   dut->owner_gen_o == gen_before + 1u,
               cell + ": owner FSM published new owner generation");
    StepCycle(dut, clk);
  }

  // 5. Re-allocate the recycled physical tag under the new path!
  //    Because u_recovery restored free_bits on rollback, allocating the next
  //    instruction reuses `old_tag` with an incremented generation `new_tag_gen`!
  dut->rec_alloc_valid_i = 1;
  dut->rec_alloc_rd_i = arch_rd;
  dut->rec_alloc_rob_gen_i = br_rob_gen + 2u;

  dut->rob_alloc_valid0_i = 1;
  dut->rob_alloc_tag0_i = old_tag;
  dut->rob_alloc_pc0_i = 0x80002000ull + (rp * 8u);
  dut->rob_alloc_num_uops0_i = 1;

  dut->eval();
  rep->Check(dut->rec_alloc_accepted_o == 1 && dut->rec_alloc_new_valid_o == 1,
             cell + ": post-rollback tag allocation accepted");
  rep->Check(dut->rob_alloc_ok0_o == 1,
             cell + ": post-rollback ROB allocation accepted");

  const uint32_t new_tag = dut->rec_alloc_new_tag_o;
  const uint32_t new_tag_gen = dut->rec_alloc_new_gen_o;
  const uint32_t new_rob_idx = dut->rob_alloc_index0_o;
  const uint32_t new_rob_gen = dut->rob_alloc_gen0_o;

  rep->Check(new_tag == old_tag,
             cell + ": recycled physical tag matches killed tag");
  rep->Check(new_tag_gen != old_tag_gen,
             cell + ": recycled physical tag carries incremented generation");
  rep->Check(new_rob_gen != old_rob_gen,
             cell + ": post-rollback ROB entry carries incremented generation");

  StepCycle(dut, clk);
  ClearInputs(dut);

  // Insert a dependent consumer into u_iq waiting on (new_tag, new_tag_gen).
  dut->iq_ins_valid_i = 1;
  dut->iq_ins_rob_index_i = new_rob_idx;
  dut->iq_ins_rob_gen_i = new_rob_gen;
  dut->iq_ins_uop_index_i = 0;
  dut->iq_ins_src1_tag_i = new_tag;
  dut->iq_ins_src1_gen_i = new_tag_gen;
  dut->iq_ins_src1_ready_i = 0;
  dut->iq_ins_src1_val_i = 0;
  dut->iq_ins_src2_tag_i = 0;
  dut->iq_ins_src2_gen_i = 0;
  dut->iq_ins_src2_ready_i = 1;
  dut->iq_ins_src2_val_i = 0x55ull;
  dut->iq_ins_dst_tag_i = (new_tag + 1u) % 64u;
  dut->iq_ins_dst_gen_i = new_tag_gen;
  dut->eval();
  rep->Check(dut->iq_ins_ready_o == 1,
             cell + ": IQ accepted consumer waiting on new generation");
  StepCycle(dut, clk);
  ClearInputs(dut);

  // Delay permutation spacing before stale arrival.
  for (uint32_t d = 0; d < delay_perm; ++d) {
    StepCycle(dut, clk);
  }

  const uint64_t poison_val = 0xDEAD0000DEAD0000ull | (rp << 8) | delay_perm;
  const uint64_t live_val = 0xCAFE000012340000ull | (rp << 8) | delay_perm;

  // If delay_perm == 3, let the new live producer complete FIRST, then inject
  // the late stale completion afterwards to verify it cannot overwrite the live
  // value or double-complete the ROB!
  if (delay_perm == 3) {
    dut->wb_valid_i[prod_src] = 1;
    dut->wb_rob_index_i[prod_src] = new_rob_idx;
    dut->wb_rob_gen_i[prod_src] = new_rob_gen;
    dut->wb_uop_index_i[prod_src] = 0;
    dut->wb_tag_i[prod_src] = new_tag;
    dut->wb_gen_i[prod_src] = new_tag_gen;
    dut->wb_x0_i[prod_src] = 0;
    dut->wb_value_valid_i[prod_src] = 1;
    dut->wb_value_i[prod_src] = live_val;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);
  }

  // 6. Inject the delayed STALE completions across:
  //    (a) u_recovery speculative credit response with old_epoch
  //    (b) u_rlink remote response with old (rob_idx, rob_gen, old_tag_gen)
  //    (c) u_iq wakeup bus with (new_tag, old_tag_gen, poison_val)
  //    (d) u_wb completion with (old_rob_idx, old_rob_gen, old_tag, new_tag_gen)
  //        [tests ROB stale rejection even if tag_gen happens to match!]
  //    (e) u_wb completion with (new_rob_idx, new_rob_gen, old_tag, old_tag_gen)
  //        [tests rename/WB stale tag_gen rejection even on a live ROB slot!]

  // (a) Stale speculative credit response returns credit and is dropped stale.
  dut->rec_rsp_valid_i = 1;
  dut->rec_rsp_id_i = cred_slot;
  dut->rec_rsp_epoch_i = old_epoch;
  dut->eval();
  rep->Check(dut->rec_rsp_dropped_stale_o == 1 && dut->rec_rsp_accepted_o == 0,
             cell + ": recovery dropped stale epoch response");
  rep->Check(dut->rec_credit_return_o == 1,
             cell + ": recovery returned credit for stale response");
  StepCycle(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->rec_credits_outstanding_o == 0,
             cell + ": zero speculative credits outstanding after stale return");

  // (b) Late remote response on u_rlink is dropped stale and never delivered.
  if (prod_src == 3 || (rp % 2u == 1u)) {
    const uint32_t deliv_before = dut->rlink_delivered_ctr_o;
    dut->rlink_rem_rsp_valid_i = 1;
    dut->rlink_rem_rsp_lid_i = rlink_lid;
    dut->rlink_rem_rsp_rob_index_i = old_rob_idx;
    dut->rlink_rem_rsp_rob_gen_i = old_rob_gen;
    dut->rlink_rem_rsp_uop_index_i = 0;
    dut->rlink_rem_rsp_dst_tag_i = old_tag;
    dut->rlink_rem_rsp_dst_gen_i = old_tag_gen;
    dut->rlink_rem_rsp_val_i = poison_val;
    StepCycle(dut, clk);
    ClearInputs(dut);
    for (int c = 0; c < 4; ++c) {
      rep->Check(dut->rlink_rsp_valid_o == 0,
                 cell + ": remote link never delivers killed response to home");
      StepCycle(dut, clk);
    }
    rep->Check(dut->rlink_delivered_ctr_o == deliv_before &&
                   dut->rlink_stale_rsp_ctr_o >= 1,
               cell + ": remote link counted stale response drop");
  }

  // (c) Stale wakeup on u_iq with (new_tag, old_tag_gen, poison_val).
  if (delay_perm != 3) {
    dut->iq_wu_override_i = 1;
    dut->iq_wu_valid_i = 1;
    dut->iq_wu_tag_i = new_tag;
    dut->iq_wu_gen_i = old_tag_gen;
    dut->iq_wu_val_i = poison_val;
    dut->iq_grant_enable_i = 1;
    dut->iq_grant_ready_i = 1;
    dut->eval();
    rep->Check(dut->iq_grant_valid_o == 0,
               cell + ": IQ refused same-cycle grant on stale wakeup gen");
    StepCycle(dut, clk);
    ClearInputs(dut);

    dut->iq_grant_enable_i = 1;
    dut->iq_grant_ready_i = 1;
    dut->eval();
    rep->Check(dut->iq_grant_valid_o == 0 && dut->iq_wu_stale_o >= 1,
               cell + ": IQ rejected stale wakeup generation");
    ClearInputs(dut);
  }

  // (d) Completion on u_wb with killed ROB generation (old_rob_gen).
  const uint32_t prf_wr_before = dut->prf_wr_ctr_o;
  dut->wb_valid_i[prod_src] = 1;
  dut->wb_rob_index_i[prod_src] = old_rob_idx;
  dut->wb_rob_gen_i[prod_src] = old_rob_gen;
  dut->wb_uop_index_i[prod_src] = 0;
  dut->wb_tag_i[prod_src] = new_tag;
  dut->wb_gen_i[prod_src] = new_tag_gen;
  dut->wb_x0_i[prod_src] = 0;
  dut->wb_value_valid_i[prod_src] = 1;
  dut->wb_value_i[prod_src] = poison_val;
  StepCycle(dut, clk);
  ClearInputs(dut);
  StepCycle(dut, clk);

  rep->Check(dut->prf_wr_ctr_o == prf_wr_before,
             cell + ": WB blocked killed-ROB completion from writing PRF");
  rep->Check(dut->wb_rob_stale_ctr_o >= 1,
             cell + ": WB counted stale ROB completion");

  // (e) Completion on u_wb with stale tag generation (old_tag_gen).
  dut->wb_valid_i[prod_src] = 1;
  dut->wb_rob_index_i[prod_src] = new_rob_idx;
  dut->wb_rob_gen_i[prod_src] = new_rob_gen;
  dut->wb_uop_index_i[prod_src] = 0;
  dut->wb_tag_i[prod_src] = new_tag;
  dut->wb_gen_i[prod_src] = old_tag_gen;
  dut->wb_x0_i[prod_src] = 0;
  dut->wb_value_valid_i[prod_src] = 1;
  dut->wb_value_i[prod_src] = poison_val;
  StepCycle(dut, clk);
  ClearInputs(dut);
  StepCycle(dut, clk);

  rep->Check(dut->prf_wr_ctr_o == prf_wr_before,
             cell + ": WB blocked stale tag-gen completion from writing PRF");
  rep->Check(dut->wb_stale_ctr_o >= 1,
             cell + ": WB counted stale tag-gen completion");

  // 7. If delay_perm != 3, now deliver the legitimate live completion and
  //    verify PRF, ready-table, IQ wakeup, and ROB retirement!
  if (delay_perm != 3) {
    // Before live completion, ready-table must report NOT written for new_tag_gen.
    dut->wb_q_valid_i = 0x1u;
    dut->wb_q_tag0_i = new_tag;
    dut->wb_q_gen0_i = new_tag_gen;
    dut->eval();
    rep->Check((dut->wb_q_written_o & 0x1u) == 0u,
               cell + ": ready-table remains clear before live completion");
    ClearInputs(dut);

    dut->wb_valid_i[prod_src] = 1;
    dut->wb_rob_index_i[prod_src] = new_rob_idx;
    dut->wb_rob_gen_i[prod_src] = new_rob_gen;
    dut->wb_uop_index_i[prod_src] = 0;
    dut->wb_tag_i[prod_src] = new_tag;
    dut->wb_gen_i[prod_src] = new_tag_gen;
    dut->wb_x0_i[prod_src] = 0;
    dut->wb_value_valid_i[prod_src] = 1;
    dut->wb_value_i[prod_src] = live_val;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);
  }

  // Verify PRF holds live_val (never poison_val) at (new_tag, new_tag_gen).
  bool prf_valid = false, prf_mismatch = false, prf_never = false;
  const uint64_t prf_val = ReadPrfTag(dut, new_tag, new_tag_gen, &prf_valid,
                                      &prf_mismatch, &prf_never);
  rep->Check(prf_valid && !prf_mismatch && !prf_never && prf_val == live_val,
             cell + ": PRF holds exact live value at new tag generation");

  // Verify ready-table reports written for (new_tag, new_tag_gen) and NOT for
  // (new_tag, old_tag_gen).
  dut->wb_q_valid_i = 0x3u;
  dut->wb_q_tag0_i = new_tag;
  dut->wb_q_gen0_i = new_tag_gen;
  dut->wb_q_tag1_i = new_tag;
  dut->wb_q_gen1_i = old_tag_gen;
  dut->eval();
  rep->Check((dut->wb_q_written_o & 0x1u) == 1u &&
                 (dut->wb_q_written_o & 0x2u) == 0u,
             cell + ": ready-table distinguishes live gen from stale gen");
  ClearInputs(dut);

  // Verify IQ consumer woke with live_val and grants cleanly.
  dut->iq_grant_enable_i = 1;
  dut->iq_grant_ready_i = 1;
  dut->eval();
  rep->Check(dut->iq_grant_valid_o == 1 && dut->iq_grant_a_o == live_val,
             cell + ": IQ consumer woke with exact live value");
  StepCycle(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->iq_count_o == 0, cell + ": IQ drained after consumer grant");

  // Verify ROB retires the live instruction cleanly.
  dut->rob_retire_req0_i = 1;
  dut->eval();
  rep->Check(dut->rob_head_ready0_o == 1 && dut->rob_retire_ack0_o == 1,
             cell + ": ROB head ready and retired live instruction");
  StepCycle(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->rob_occupied_o == 0 && dut->rob_retired_total_o == 1,
             cell + ": ROB empty and retired_total == 1 after retirement");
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

  // 32 rollback points x 4 delay permutations = 128 cells
  for (uint32_t rp = 0; rp < 32; ++rp) {
    for (uint32_t d = 0; d < 4; ++d) {
      RunCell(&dut, &clk, &rep, rp, d);
    }
  }

  std::ostringstream detail;
  detail << "cells=128 rollback_points=32 delay_perms=4 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << clk.cycle();
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
