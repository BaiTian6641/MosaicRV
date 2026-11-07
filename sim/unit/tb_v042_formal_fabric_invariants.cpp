// ============================================================================
// tb_v042_formal_fabric_invariants.cpp -- V-042 (CASE=formal.fabric_local_invariants)
//
// Verifies the 5 fabric local protocol invariants across mosaic_lease_alloc,
// mosaic_owner_fsm, mosaic_result_fifo, mosaic_remote_link, mosaic_wb_arbiter,
// mosaic_prf, mosaic_recovery, mosaic_rob, and mosaic_iq:
//   - F1 (no_dual_owner)
//   - F2 (no_stale_write)
//   - F3 (credit_conservation)
//   - F4 (no_commit_after_kill)
//   - F5 (drain_before_publish)
// and verifies that all 5 non-vacuity traffic covers are reached.
// ============================================================================

#include "Vmosaic_formal_coverage_tb.h"
#include "formal_coverage_common.h"

namespace {

using namespace mosaic_formal_cov;

void ExerciseF1LeaseAndOwnerExclusivity(FormalCoverageHarness& h) {
  h.ClearStimulus();
  // Request two leases simultaneously across disjoint/shared pool masks
  h.dut->lease_req_valid_i = 0x3u;
  h.dut->lease_req_mask_i = (0x5u << 4) | 0x3u;
  h.Eval();
  const uint32_t id0 = h.dut->lease_grant_id0_o;
  const uint32_t id1 = h.dut->lease_grant_id1_o;
  h.Tick();
  h.dut->lease_req_valid_i = 0;
  h.Eval();
  h.Check(h.dut->lease_live_count_o >= 2u,
          "V-042: F1: two concurrent lease grants are live without slot collision");

  // Release lease 0, cancel lease 1
  h.dut->lease_rel_valid_i = 1;
  h.dut->lease_rel_id_i = id0;
  h.dut->lease_can_valid_i = 1;
  h.dut->lease_can_id_i = id1;
  h.Eval();
  h.Check(h.dut->lease_rel_ok_o != 0, "V-042: F1: lease 0 release accepted");
  h.Check(h.dut->lease_can_ok_o != 0, "V-042: F1: lease 1 cancel accepted");
  h.Tick();
  h.dut->lease_rel_valid_i = 0;
  h.dut->lease_can_valid_i = 0;
  h.Eval();

  // Grant two more leases so live_count >= 2 while rel_ok > 0 and can_ok > 0 (hits cover[0])
  h.dut->lease_req_valid_i = 0x3u;
  h.dut->lease_req_mask_i = (0x1u << 4) | 0x1u;
  h.Eval();
  const uint32_t id2 = h.dut->lease_grant_id0_o;
  const uint32_t id3 = h.dut->lease_grant_id1_o;
  h.Tick();
  h.dut->lease_req_valid_i = 0;
  h.Eval();
  h.Check(h.dut->lease_live_count_o == 2u,
          "V-042: F1: second pair of leases allocated cleanly");

  // Clean up leases 2 & 3
  h.dut->lease_rel_valid_i = 1;
  h.dut->lease_rel_id_i = id2;
  h.dut->lease_can_valid_i = 1;
  h.dut->lease_can_id_i = id3;
  h.Tick();
  h.dut->lease_rel_valid_i = 0;
  h.dut->lease_can_valid_i = 0;
  h.Eval();
  h.Check(h.dut->lease_live_count_o == 0u,
          "V-042: F1/F3: all leases returned to 0 live count");
}

void ExerciseF2NoStaleWrite(FormalCoverageHarness& h) {
  h.ClearStimulus();
  // Allocate ROB entry 0 and rename tag in u_recovery
  h.dut->rob_alloc_valid0_i = 1;
  h.dut->rob_alloc_tag0_i = 32;
  h.dut->rob_alloc_pc0_i = 0x80000000ULL;
  h.dut->rob_alloc_num_uops0_i = 1;
  h.dut->rec_alloc_valid_i = 1;
  h.dut->rec_alloc_rd_i = 5;
  h.dut->rec_alloc_rob_gen_i = 0;
  h.Eval();
  const uint32_t rob_idx = h.dut->rob_alloc_index0_o;
  const uint32_t rob_gen = h.dut->rob_alloc_gen0_o;
  const uint32_t dst_tag = h.dut->rec_alloc_new_tag_o;
  const uint32_t dst_gen = h.dut->rec_alloc_new_gen_o;
  h.Tick();
  h.dut->rob_alloc_valid0_i = 0;
  h.dut->rec_alloc_valid_i = 0;
  h.Eval();

  const uint32_t prf_wr_before = h.dut->prf_wr_ctr_o;

  // 1. Attempt a STALE writeback (wrong generation dst_gen ^ 1)
  // Cycle 1: u_wb captures prod_ev[0] into pend_ev[0]; Cycle 2: u_wb publishes
  h.dut->wb_valid0_i = 1;
  h.dut->wb_rob_index0_i = rob_idx;
  h.dut->wb_rob_gen0_i = rob_gen;
  h.dut->wb_uop_index0_i = 0;
  h.dut->wb_tag0_i = dst_tag;
  h.dut->wb_gen0_i = dst_gen ^ 1u;
  h.dut->wb_value_valid0_i = 1;
  h.dut->wb_value0_i = 0xBAD0DEADULL;
  h.Tick();
  h.dut->wb_valid0_i = 0;
  h.Tick();
  h.Eval();
  h.Check(h.dut->wb_stale_ctr_o == 1u,
          "V-042: F2: writeback arbiter detected and counted stale PRF generation");
  h.Check(h.dut->prf_wr_ctr_o == prf_wr_before,
          "V-042: F2: stale writeback did NOT write into PRF");

  // 2. Now perform the VALID writeback (matching dst_gen)
  h.dut->wb_valid0_i = 1;
  h.dut->wb_rob_index0_i = rob_idx;
  h.dut->wb_rob_gen0_i = rob_gen;
  h.dut->wb_uop_index0_i = 0;
  h.dut->wb_tag0_i = dst_tag;
  h.dut->wb_gen0_i = dst_gen;
  h.dut->wb_value_valid0_i = 1;
  h.dut->wb_value0_i = 0x12345678ULL;
  h.Tick();
  h.dut->wb_valid0_i = 0;
  h.Tick();
  h.Eval();
  h.Check(h.dut->prf_wr_ctr_o == prf_wr_before + 1u,
          "V-042: F2: valid writeback committed to PRF");

  // 3. Inject a stale remote response into u_rlink (no matching live request)
  h.dut->rlink_rem_rsp_valid_i = 1;
  h.dut->rlink_rem_rsp_lid_i = 0;
  h.dut->rlink_rem_rsp_rob_index_i = 7;
  h.dut->rlink_rem_rsp_rob_gen_i = 3;
  h.dut->rlink_rem_rsp_dst_tag_i = 40;
  h.dut->rlink_rem_rsp_dst_gen_i = 2;
  h.dut->rlink_rem_rsp_val_i = 0xDEADULL;
  h.Tick();
  h.dut->rlink_rem_rsp_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rlink_stale_rsp_ctr_o > 0u,
          "V-042: F2: remote link rejected and counted stale response");
  h.Check(h.dut->rlink_delivered_ctr_o == 0u,
          "V-042: F2: stale remote response was never delivered");
}

void ExerciseF3AndF4CreditConservationAndKill(FormalCoverageHarness& h) {
  h.ClearStimulus();
  // Push 2 entries into u_rfifo while consumer is stalled (backpressure)
  h.dut->rfifo_c_ready_i = 0;
  h.dut->rfifo_p_valid_i = 0x3u;
  h.dut->rfifo_p_rob_index_i[0] = 4;
  h.dut->rfifo_p_rob_gen_i[0] = 1;
  h.dut->rfifo_p_data_i[0] = 0xAAAAULL;
  h.dut->rfifo_p_rob_index_i[1] = 5;
  h.dut->rfifo_p_rob_gen_i[1] = 1;
  h.dut->rfifo_p_data_i[1] = 0xBBBBULL;
  h.Tick();
  h.dut->rfifo_p_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rfifo_count_o == 2u,
          "V-042: F3: result FIFO reached full 2-slot occupancy under backpressure");

  // Kill entry (rob_index=4, rob_gen=1) while entry 5 remains live
  h.dut->rfifo_kill_valid_i = 1;
  h.dut->rfifo_kill_all_i = 0;
  h.dut->rfifo_kill_rob_index_i = 4;
  h.dut->rfifo_kill_rob_gen_i = 1;
  h.Eval();
  h.Tick();
  h.dut->rfifo_kill_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rfifo_kill_ctr_o == 1u,
          "V-042: F4: killed entry removed from result FIFO");
  h.Check(h.dut->rfifo_count_o == 1u,
          "V-042: F3: result FIFO occupancy conserved after selective kill");

  // Pop the surviving entry (rob_index=5, rob_gen=1)
  h.Check(h.dut->rfifo_c_valid_o != 0 && h.dut->rfifo_c_rob_index_o == 5u,
          "V-042: F4: surviving entry at head is rob_index=5, not killed rob_index=4");
  h.dut->rfifo_c_ready_i = 1;
  h.Tick();
  h.dut->rfifo_c_ready_i = 0;
  h.Eval();
  h.Check(h.dut->rfifo_count_o == 0u,
          "V-042: F3: result FIFO drained to 0 with exact credit conservation");

  // Issue a remote link request, kill it in flight, then send delayed response
  h.dut->rlink_req_valid_i = 1;
  h.dut->rlink_req_rob_index_i = 6;
  h.dut->rlink_req_rob_gen_i = 1;
  h.dut->rlink_req_uop_index_i = 0;
  h.dut->rlink_req_dst_tag_i = 35;
  h.dut->rlink_req_dst_gen_i = 1;
  h.dut->rlink_req_s1_i = 100;
  h.dut->rlink_req_s2_i = 200;
  h.Eval();
  const uint32_t lid = h.dut->rlink_rem_req_lid_o;
  h.Tick();
  h.dut->rlink_req_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rlink_outstanding_o == 1u,
          "V-042: F3: remote link tracks 1 outstanding request");

  // Kill the in-flight remote request
  h.dut->rlink_kill_valid_i = 1;
  h.dut->rlink_kill_rob_index_i = 6;
  h.dut->rlink_kill_rob_gen_i = 1;
  h.dut->rlink_kill_uop_index_i = 0;
  h.Tick();
  h.dut->rlink_kill_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rlink_killed_ctr_o == 1u && h.dut->rlink_outstanding_o == 0u,
          "V-042: F4: killed remote request reclaimed immediately");

  // Delayed response arrives for killed request -> must be dropped as stale
  h.dut->rlink_rem_rsp_valid_i = 1;
  h.dut->rlink_rem_rsp_lid_i = lid;
  h.dut->rlink_rem_rsp_rob_index_i = 6;
  h.dut->rlink_rem_rsp_rob_gen_i = 1;
  h.dut->rlink_rem_rsp_uop_index_i = 0;
  h.dut->rlink_rem_rsp_dst_tag_i = 35;
  h.dut->rlink_rem_rsp_dst_gen_i = 1;
  h.dut->rlink_rem_rsp_val_i = 300;
  h.Tick();
  h.dut->rlink_rem_rsp_valid_i = 0;
  h.Eval();
  h.Check(h.dut->rlink_delivered_ctr_o == 0u,
          "V-042: F4: delayed response for killed remote op was NOT delivered");
}

void ExerciseF5DrainBeforePublish(FormalCoverageHarness& h) {
  h.ClearStimulus();
  // Admit 1 uop, 1 res, and 1 credit into u_owner while in S_IDLE
  h.dut->owner_uop_new_i = 1;
  h.dut->owner_res_new_i = 1;
  h.dut->owner_crd_new_i = 1;
  h.Tick();
  h.dut->owner_uop_new_i = 0;
  h.dut->owner_res_new_i = 0;
  h.dut->owner_crd_new_i = 0;
  h.Eval();

  const uint32_t gen_before = h.dut->owner_gen_o;

  // Send reconfiguration request (seq = 1)
  h.dut->owner_ctrl_valid_i = 1;
  h.dut->owner_ctrl_seq_i = 1;
  h.Eval();
  h.Check(h.dut->owner_ctrl_ok_o != 0,
          "V-042: F5: owner FSM accepted control reconfiguration request");
  h.Tick();
  h.dut->owner_ctrl_valid_i = 0;
  h.Eval();

  // S_STOP -> S_DRAIN
  h.Check(h.dut->owner_stop_admit_o != 0,
          "V-042: F5: owner FSM stops admitting new work immediately");
  h.Check(h.dut->owner_publish_o == 0,
          "V-042: F5: owner FSM does not publish before drain completes");
  h.Tick();

  // Now in S_DRAIN (state == 2): drain uop, then res, then crd
  h.Check(h.dut->owner_state_o == 2u,
          "V-042: F5: owner FSM is in S_DRAIN while outstanding counters > 0");
  h.dut->owner_uop_done_i = 1;
  h.Tick();
  h.dut->owner_uop_done_i = 0;
  h.Check(h.dut->owner_publish_o == 0,
          "V-042: F5: owner FSM still waiting for res and crd to drain");

  h.dut->owner_res_done_i = 1;
  h.dut->owner_crd_done_i = 1;
  h.Tick();
  h.dut->owner_res_done_i = 0;
  h.dut->owner_crd_done_i = 0;
  // Next cycle transitions S_DRAIN -> S_ACK once all three counts are 0
  h.Tick();
  h.Check(h.dut->owner_ack_req_o != 0,
          "V-042: F5: owner FSM requests barrier ack only after all 3 classes drained to 0");

  // Provide barrier ack -> transitions to S_PUBLISH
  h.dut->owner_ack_valid_i = 1;
  h.Tick();
  h.dut->owner_ack_valid_i = 0;
  h.Eval();
  h.Check(h.dut->owner_publish_o != 0,
          "V-042: F5: owner FSM pulses o_publish after drain and barrier ack");
  h.Tick();
  h.Check(h.dut->owner_gen_o == gen_before + 1u,
          "V-042: F5: owner generation incremented after publish");
}

}  // namespace

int main(int argc, char** argv) {
  FormalCoverageHarness h(argc, argv, "formal.fabric_local_invariants");
  h.Reset();

  ExerciseF1LeaseAndOwnerExclusivity(h);
  ExerciseF2NoStaleWrite(h);
  ExerciseF3AndF4CreditConservationAndKill(h);
  ExerciseF5DrainBeforePublish(h);

  const uint8_t fail_mask = h.dut->fabric_inv_fail_mask_o;
  h.Check((fail_mask & 0x01u) == 0,
          "V-042: F1_NO_DUAL_OWNER: no two live leases share a pool slot and no admit occurs after stop_admit");
  h.Check((fail_mask & 0x02u) == 0,
          "V-042: F2_NO_STALE_WRITE: no stale generation writeback mutates PRF or delivers on remote link");
  h.Check((fail_mask & 0x04u) == 0,
          "V-042: F3_CREDIT_CONSERVATION: push - pop - kill == occupancy across result FIFO and lease allocator");
  h.Check((fail_mask & 0x08u) == 0,
          "V-042: F4_NO_COMMIT_AFTER_KILL: killed operations never pop valid, grant, or commit");
  h.Check((fail_mask & 0x10u) == 0,
          "V-042: F5_DRAIN_BEFORE_PUBLISH: old generation traffic drains to 0 before new owner generation publishes");
  h.Check(h.dut->fabric_cover_hits_o == 0x1Fu,
          "V-042: FABRIC_COVER: all 5 non-vacuity fabric traffic covers hit (0x1F)");

  char detail[256];
  std::snprintf(
      detail, sizeof(detail),
      "cycles=%llu checks=%llu fabric_checks=%u cover_mask=0x%02x",
      static_cast<unsigned long long>(h.cycle),
      static_cast<unsigned long long>(h.checks),
      static_cast<unsigned>(h.dut->fabric_check_ctr_o),
      static_cast<unsigned>(h.dut->fabric_cover_hits_o));
  return h.FinishPass(detail);
}
