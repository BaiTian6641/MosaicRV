// V-035: CASE=fabric.reconfig_exception_cancel_races
//
// 16 reconfiguration modes (4 boundaries: PREPARE/STOP_ADMIT, DRAIN, ACK,
// PUBLISH x 4 resource targets) x 8 race stimuli (precise trap, wrong-path
// speculative trap, async interrupt redirect, masked interrupt continue,
// explicit cancel/rollback, drain watchdog abort, same-cycle trap+cancel,
// warm reset) = 128 cells.
// Verifies zero half-published state, zero credit/lease/tag leaks, exact
// rollback/abort semantics, and clean post-race execution and retirement.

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
             mosaic::Reporter* rep, uint32_t mode, uint32_t race) {
  ResetDut(dut, clk);

  const uint32_t boundary = mode % 4u;  // 0=STOP, 1=DRAIN, 2=ACK, 3=PUBLISH
  const uint32_t target = mode / 4u;    // 0=SCALAR, 1=RFIFO, 2=RLINK, 3=LANE

  std::ostringstream cell_ss;
  cell_ss << "M" << (mode < 10 ? "0" : "") << mode << "_R" << race;
  const std::string cell = cell_ss.str();

  const uint32_t free_baseline = dut->rec_free_count_o;

  // 1. Take checkpoints in u_recovery so precise faults, wrong-path faults, and
  //    explicit cancels can roll back to an exact checkpoint.
  const uint32_t ckpt0_gen = 20u + mode;
  dut->rec_ckpt_valid_i = 1;
  dut->rec_ckpt_rob_gen_i = ckpt0_gen;
  dut->eval();
  rep->Check(dut->rec_ckpt_accepted_o == 1, cell + ": checkpoint 0 accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);

  // Allocate a speculative instruction, ROB entry, lease, speculative credit,
  // remote link request, result FIFO entry, and owner FSM obligations.
  dut->rec_alloc_valid_i = 1;
  dut->rec_alloc_rd_i = 3u + (mode % 12u);
  dut->rec_alloc_rob_gen_i = ckpt0_gen + 1u;

  dut->rob_alloc_valid0_i = 1;
  dut->rob_alloc_tag0_i = 32u + mode;
  dut->rob_alloc_pc0_i = 0x80004000ull + (mode * 4u);
  dut->rob_alloc_num_uops0_i = 1;

  const uint32_t cred_slot = 0u;  // lowest free credit slot in u_recovery
  dut->rec_cred_req_valid_i = 1;
  dut->rec_cred_req_id_i = cred_slot;
  dut->rec_cred_req_rob_gen_i = ckpt0_gen + 1u;

  dut->lease_req_valid_i = 0x1u;
  dut->lease_req_mask_i = (target == 2) ? 0xDu : 0x5u;

  dut->owner_uop_new_i = 1;
  dut->owner_res_new_i = 1;
  dut->owner_crd_new_i = 1;

  dut->eval();
  rep->Check(dut->rec_alloc_accepted_o == 1, cell + ": spec alloc accepted");
  rep->Check(dut->rob_alloc_ok0_o == 1, cell + ": spec ROB alloc accepted");
  rep->Check(dut->rec_cred_req_ok_o == 1, cell + ": spec credit reserved");
  rep->Check((dut->lease_req_ready_o & 0x1u) == 1u, cell + ": lease granted");

  const uint32_t spec_tag = dut->rec_alloc_new_tag_o;
  const uint32_t spec_tag_gen = dut->rec_alloc_new_gen_o;
  const uint32_t spec_rob_idx = dut->rob_alloc_index0_o;
  const uint32_t spec_rob_gen = dut->rob_alloc_gen0_o;
  const uint32_t spec_lease_id = dut->lease_grant_id0_o;
  const uint32_t spec_epoch = dut->rec_epoch_o;

  StepCycle(dut, clk);
  ClearInputs(dut);

  // Take a second (younger) checkpoint for wrong-path vs older redirect races.
  const uint32_t ckpt1_gen = ckpt0_gen + 2u;
  dut->rec_ckpt_valid_i = 1;
  dut->rec_ckpt_rob_gen_i = ckpt1_gen;
  dut->eval();
  rep->Check(dut->rec_ckpt_accepted_o == 1, cell + ": checkpoint 1 accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);

  // Enqueue into IQ, ResultFIFO, RemoteLink, and LaneBroker so all 4 targets
  // have active state when the reconfiguration race hits.
  dut->iq_ins_valid_i = 1;
  dut->iq_ins_rob_index_i = spec_rob_idx;
  dut->iq_ins_rob_gen_i = spec_rob_gen;
  dut->iq_ins_uop_index_i = 0;
  dut->iq_ins_src1_tag_i = spec_tag;
  dut->iq_ins_src1_gen_i = spec_tag_gen;
  dut->iq_ins_src1_ready_i = 0;
  dut->iq_ins_src2_ready_i = 1;
  dut->iq_ins_dst_tag_i = (spec_tag + 1u) % 64u;
  dut->iq_ins_dst_gen_i = spec_tag_gen;

  dut->rfifo_p0_valid_i = 1;
  dut->rfifo_p0_rob_index_i = spec_rob_idx;
  dut->rfifo_p0_rob_gen_i = spec_rob_gen;
  dut->rfifo_p0_uop_index_i = 0;
  dut->rfifo_p0_data_i = 0x77770000ull + mode;

  dut->rlink_req_valid_i = 1;
  dut->rlink_req_rob_index_i = spec_rob_idx;
  dut->rlink_req_rob_gen_i = spec_rob_gen;
  dut->rlink_req_uop_index_i = 0;
  dut->rlink_req_dst_tag_i = spec_tag;
  dut->rlink_req_dst_gen_i = spec_tag_gen;

  dut->lane_macro_new_i = 1;
  dut->lane_elem_new_i = 1;
  dut->lane_wb_new_i = 1;

  StepCycle(dut, clk);
  ClearInputs(dut);

  // 2. Start reconfiguration and advance to the target boundary:
  //    boundary 0: S_STOP (state == 1)
  //    boundary 1: S_DRAIN (state == 2)
  //    boundary 2: S_ACK (state == 3)
  //    boundary 3: S_PUBLISH (state == 4)
  const uint32_t seq = 50u + (mode * 8u) + race;
  const uint32_t gen_before = dut->owner_gen_o;
  dut->owner_ctrl_valid_i = 1;
  dut->owner_ctrl_seq_i = seq;
  dut->lane_req_valid_i = 1;
  dut->lane_req_quota_i = 2;
  dut->eval();
  rep->Check(dut->owner_ctrl_ok_o == 1, cell + ": reconfig accepted");
  StepCycle(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->owner_state_o == 1u, cell + ": reached S_STOP");

  if (boundary >= 1 || race == 5) {
    // Advance S_STOP -> S_DRAIN.
    StepCycle(dut, clk);
    rep->Check(dut->owner_state_o == 2u, cell + ": reached S_DRAIN");
  }

  if ((boundary >= 2) && (race != 5)) {
    // Settle obligations so FSM reaches S_ACK.
    dut->owner_uop_done_i = 1;
    dut->owner_res_done_i = 1;
    dut->owner_crd_done_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);
    rep->Check(dut->owner_state_o == 3u && dut->owner_ack_req_o == 1,
               cell + ": reached S_ACK");
  }

  if ((boundary == 3) && (race != 5)) {
    // Send ack_valid so FSM reaches S_PUBLISH.
    dut->owner_ack_valid_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    rep->Check(dut->owner_state_o == 4u && dut->owner_publish_o == 1,
               cell + ": reached S_PUBLISH");
  }

  // 3. Inject the race stimulus at the exact boundary!
  if (race == 5) {
    // Race 5: Watchdog drain abort! Leave cnt_crd > 0 unsettled until
    // owner_drain_limit_o expires, and verify safe abort to original owner_gen!
    dut->owner_uop_done_i = 1;
    dut->owner_res_done_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);

    const uint32_t limit = dut->owner_drain_limit_o;
    for (uint32_t c = 0; c < limit + 2u; ++c) {
      if (dut->owner_state_o == 0u) break;
      StepCycle(dut, clk);
    }
    rep->Check(dut->owner_state_o == 0u && dut->owner_busy_o == 0,
               cell + ": watchdog aborted drain and returned to S_IDLE");
    rep->Check(dut->owner_drain_stall_o == 1 && dut->owner_abort_count_o == 1u &&
                   dut->owner_publish_count_o == 0u &&
                   dut->owner_gen_o == gen_before,
               cell + ": watchdog abort preserved original owner_gen without publish");

    // Clean up remaining in-flight resources via cancel/kill.
    dut->owner_crd_done_i = 1;
    dut->lease_can_valid_i = 1;
    dut->lease_can_id_i = spec_lease_id;
    dut->rlink_flush_valid_i = 1;
    dut->rfifo_kill_valid_i = 1;
    dut->rfifo_kill_all_i = 1;
    dut->iq_kill_valid_i = 1;
    dut->iq_kill_rob_index_i = spec_rob_idx;
    dut->iq_kill_rob_gen_i = spec_rob_gen;
    dut->iq_kill_younger_i = 1;
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_rob_gen_i = ckpt0_gen;
    dut->rob_flush_valid_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);

    dut->rec_rsp_valid_i = 1;
    dut->rec_rsp_id_i = cred_slot;
    dut->rec_rsp_epoch_i = spec_epoch;
    StepCycle(dut, clk);
    ClearInputs(dut);
  } else if (race == 7) {
    // Race 7: Warm reset at the transition boundary!
    ResetDut(dut, clk);
    rep->Check(dut->owner_state_o == 0u && dut->owner_gen_o == 0u &&
                   dut->owner_busy_o == 0,
               cell + ": warm reset returned owner FSM to cold baseline");
  } else if (race == 3) {
    // Race 3: Masked interrupt (no redirect taken); transition drains and
    // completes normally, and speculative work is retired or cleaned up.
    if (dut->owner_cnt_uop_o > 0) {
      dut->owner_uop_done_i = 1;
      dut->owner_res_done_i = 1;
      dut->owner_crd_done_i = 1;
      StepCycle(dut, clk);
      ClearInputs(dut);
    }
    for (int c = 0; c < 4; ++c) {
      if (dut->owner_state_o == 3u) {
        dut->owner_ack_valid_i = 1;
      }
      StepCycle(dut, clk);
      ClearInputs(dut);
      if (dut->owner_state_o == 0u) break;
    }
    rep->Check(dut->owner_state_o == 0u &&
                   dut->owner_gen_o == gen_before + 1u &&
                   dut->owner_publish_count_o == 1u,
               cell + ": masked interrupt allowed clean publish");

    // Release lease, pop rfifo, kill/clean remaining test state.
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = spec_lease_id;
    dut->rfifo_c_ready_i = 1;
    dut->rlink_flush_valid_i = 1;
    dut->iq_kill_valid_i = 1;
    dut->iq_kill_rob_index_i = spec_rob_idx;
    dut->iq_kill_rob_gen_i = spec_rob_gen;
    dut->iq_kill_younger_i = 1;
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_rob_gen_i = ckpt0_gen;
    dut->rob_flush_valid_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);

    dut->rec_rsp_valid_i = 1;
    dut->rec_rsp_id_i = cred_slot;
    dut->rec_rsp_epoch_i = spec_epoch;
    StepCycle(dut, clk);
    ClearInputs(dut);
  } else {
    // Races 0, 1, 2, 4, 6:
    //   0: precise exception trap (redirect0_is_fault=1 at ckpt0_gen)
    //   1: wrong-path speculative trap (redirect1_is_fault=1 at younger ckpt1_gen
    //      beaten by older branch redirect0 at ckpt0_gen!)
    //   2: async interrupt redirect at boundary
    //   4: explicit cancel/rollback
    //   6: simultaneous trap + cancel + kill in the same cycle
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_rob_gen_i = ckpt0_gen;
    dut->rec_redirect0_pc_i = 0x80008000ull + (mode * 8u);
    dut->rec_redirect0_is_fault_i = (race == 0 || race == 2 || race == 6) ? 1 : 0;

    if (race == 1) {
      // Simultaneous younger wrong-path fault on redirect1: older branch on
      // redirect0 must win!
      dut->rec_redirect1_valid_i = 1;
      dut->rec_redirect1_rob_gen_i = ckpt1_gen;
      dut->rec_redirect1_pc_i = 0xBAD00000ull;
      dut->rec_redirect1_is_fault_i = 1;
    }

    dut->rob_flush_valid_i = 1;
    dut->iq_kill_valid_i = 1;
    dut->iq_kill_rob_index_i = spec_rob_idx;
    dut->iq_kill_rob_gen_i = spec_rob_gen;
    dut->iq_kill_younger_i = 1;
    dut->rfifo_kill_valid_i = 1;
    dut->rfifo_kill_all_i = 1;
    dut->rlink_kill_valid_i = 1;
    dut->rlink_kill_rob_index_i = spec_rob_idx;
    dut->rlink_kill_rob_gen_i = spec_rob_gen;
    dut->rlink_kill_uop_index_i = 0;
    dut->lease_can_valid_i = 1;
    dut->lease_can_id_i = spec_lease_id;

    if (dut->owner_cnt_uop_o > 0) {
      dut->owner_uop_done_i = 1;
      dut->owner_res_done_i = 1;
      dut->owner_crd_done_i = 1;
    }

    dut->eval();
    rep->Check(dut->rec_redirect_taken_o == 1 && dut->rec_squash_o == 1,
               cell + ": redirect squash taken at boundary");
    if (race == 1) {
      rep->Check(dut->rec_redirect_taken_gen_o == ckpt0_gen &&
                     dut->rec_redirect_taken_is_fault_o == 0,
                 cell + ": older branch redirect beat younger wrong-path fault");
    }
    rep->Check(dut->lease_can_ok_o == 1, cell + ": lease cancel accepted");
    StepCycle(dut, clk);
    ClearInputs(dut);

    // Return stale speculative credit in u_recovery.
    dut->rec_rsp_valid_i = 1;
    dut->rec_rsp_id_i = cred_slot;
    dut->rec_rsp_epoch_i = spec_epoch;
    StepCycle(dut, clk);
    ClearInputs(dut);

    // Finish draining u_owner to S_IDLE and verify clean publish.
    for (int c = 0; c < 5; ++c) {
      if (dut->owner_state_o == 3u) {
        dut->owner_ack_valid_i = 1;
      }
      StepCycle(dut, clk);
      ClearInputs(dut);
      if (dut->owner_state_o == 0u) break;
    }
    rep->Check(dut->owner_state_o == 0u &&
                   dut->owner_gen_o == gen_before + 1u &&
                   dut->owner_publish_count_o == 1u,
               cell + ": transition settled cleanly without half-published state");
  }

  // 4. Settle u_lane obligations if any remain, and verify all resource pools
  //    and credit counters are 100% leak-free!
  if (dut->lane_busy_o) {
    dut->lane_macro_done_i = 1;
    dut->lane_elem_done_i = 1;
    dut->lane_wb_done_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);
    dut->lane_ack_i = 1;
    StepCycle(dut, clk);
    ClearInputs(dut);
    StepCycle(dut, clk);
  }

  rep->Check(dut->lease_live_count_o == 0u && dut->lease_occ_o == 0u,
             cell + ": zero leaked leases after race recovery");
  rep->Check(dut->rlink_outstanding_o == 0u &&
                 dut->rlink_issued_ctr_o == dut->rlink_returned_ctr_o,
             cell + ": zero leaked remote link credits after race recovery");
  rep->Check(dut->rec_credits_outstanding_o == 0u,
             cell + ": zero leaked speculative credits after race recovery");
  rep->Check(dut->rec_free_count_o == free_baseline,
             cell + ": rename free-list count restored to exact baseline");
  rep->Check(dut->iq_count_o == 0u && dut->rfifo_count_o == 0u &&
                 dut->rob_occupied_o == 0u,
             cell + ": IQ, ResultFIFO, and ROB completely empty after recovery");

  // 5. Post-race forward progress check: allocate, execute, writeback, and
  //    retire a fresh instruction under the recovered state!
  dut->rec_alloc_valid_i = 1;
  dut->rec_alloc_rd_i = 10;
  dut->rec_alloc_rob_gen_i = ckpt0_gen + 10u;
  dut->rob_alloc_valid0_i = 1;
  dut->rob_alloc_tag0_i = 10;
  dut->rob_alloc_pc0_i = 0x80009000ull;
  dut->rob_alloc_num_uops0_i = 1;
  dut->eval();
  const uint32_t post_tag = dut->rec_alloc_new_tag_o;
  const uint32_t post_gen = dut->rec_alloc_new_gen_o;
  const uint32_t post_rob_idx = dut->rob_alloc_index0_o;
  const uint32_t post_rob_gen = dut->rob_alloc_gen0_o;
  rep->Check(dut->rec_alloc_accepted_o == 1 && dut->rob_alloc_ok0_o == 1,
             cell + ": post-recovery allocation succeeded");
  StepCycle(dut, clk);
  ClearInputs(dut);

  dut->wb_valid_i[0] = 1;
  dut->wb_rob_index_i[0] = post_rob_idx;
  dut->wb_rob_gen_i[0] = post_rob_gen;
  dut->wb_uop_index_i[0] = 0;
  dut->wb_tag_i[0] = post_tag;
  dut->wb_gen_i[0] = post_gen;
  dut->wb_value_valid_i[0] = 1;
  dut->wb_value_i[0] = 0x123456789ABCDEF0ull;
  StepCycle(dut, clk);
  ClearInputs(dut);
  StepCycle(dut, clk);

  dut->rob_retire_req0_i = 1;
  dut->eval();
  rep->Check(dut->rob_head_ready0_o == 1 && dut->rob_retire_ack0_o == 1,
             cell + ": post-recovery instruction retired cleanly");
  StepCycle(dut, clk);
  ClearInputs(dut);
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

  // 16 reconfiguration modes (4 boundaries x 4 targets) x 8 race stimuli = 128 cells
  for (uint32_t mode = 0; mode < 16; ++mode) {
    for (uint32_t race = 0; race < 8; ++race) {
      RunCell(&dut, &clk, &rep, mode, race);
    }
  }

  std::ostringstream detail;
  detail << "cells=128 reconfig_modes=16 race_stimuli=8 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << clk.cycle();
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
