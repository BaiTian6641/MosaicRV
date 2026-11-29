// Simulation wrapper for Stage G1 fabric-transition-v1 verification cases:
//   - V-029: CASE=fabric.stale_completion_rollback
//   - V-034: CASE=fabric.reconfig_drain_publish
//   - V-035: CASE=fabric.reconfig_exception_cancel_races
//
// Instantiates the real shipping RTL modules and wires the completion/writeback
// pipeline directly:
//   * mosaic_wb_arbiter  (u_wb)
//   * mosaic_prf         (u_prf)
//   * mosaic_recovery    (u_recovery)
//   * mosaic_rob         (u_rob)
//   * mosaic_iq          (u_iq)
//   * mosaic_remote_link (u_rlink)
//   * mosaic_owner_fsm   (u_owner)
//   * mosaic_lease_alloc (u_lease)
//   * mosaic_lane_broker (u_lane)
//   * mosaic_result_fifo (u_rfifo)

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off PINCONNECTEMPTY */
`include "mosaic_uop_pkg.sv"

`default_nettype none
`resetall

module mosaic_fabric_transition_tb (
    input  logic        clk,
    input  logic        rst,

    // =========================================================================
    // 1. Writeback Arbiter (u_wb, 4 sources: 0=ALU, 1=LOAD, 2=DIV, 3=REMOTE_VEC)
    // =========================================================================
    input  logic        wb_valid_i       [0:3],
    input  logic [31:0] wb_rob_index_i   [0:3],
    input  logic [31:0] wb_rob_gen_i     [0:3],
    input  logic [31:0] wb_uop_index_i   [0:3],
    input  logic [31:0] wb_tag_i         [0:3],
    input  logic [31:0] wb_gen_i         [0:3],
    input  logic        wb_x0_i          [0:3],
    input  logic        wb_value_valid_i [0:3],
    input  logic [63:0] wb_value_i       [0:3],
    input  logic        wb_exc_valid_i   [0:3],
    input  logic        wb_is_store_i    [0:3],
    input  logic        wb_is_load_i     [0:3],
    output logic        wb_ready_o       [0:3],

    // Ready-table queries on u_wb
    input  logic [2:0]  wb_q_valid_i,
    input  logic [31:0] wb_q_tag0_i,
    input  logic [31:0] wb_q_tag1_i,
    input  logic [31:0] wb_q_tag2_i,
    input  logic [31:0] wb_q_gen0_i,
    input  logic [31:0] wb_q_gen1_i,
    input  logic [31:0] wb_q_gen2_i,
    output logic [2:0]  wb_q_written_o,

    output logic        wb_wu_valid_o,
    output logic [31:0] wb_wu_tag_o,
    output logic [31:0] wb_wu_gen_o,
    output logic [63:0] wb_wu_val_o,

    output logic [31:0] wb_wr_ctr_o,
    output logic [31:0] wb_wake_ctr_o,
    output logic [31:0] wb_stale_ctr_o,
    output logic [31:0] wb_dup_ctr_o,
    output logic [31:0] wb_rob_stale_ctr_o,
    output logic [31:0] wb_rob_dup_ctr_o,
    output logic [31:0] wb_rob_ok_ctr_o,
    output logic [31:0] wb_pub_ctr_o,

    // =========================================================================
    // 2. Physical Register File Read Ports (u_prf, 4 banks)
    // =========================================================================
    input  logic [3:0]  prf_rd_valid_i,
    input  logic [31:0] prf_rd_tag0_i,
    input  logic [31:0] prf_rd_tag1_i,
    input  logic [31:0] prf_rd_tag2_i,
    input  logic [31:0] prf_rd_tag3_i,
    input  logic [31:0] prf_rd_gen0_i,
    input  logic [31:0] prf_rd_gen1_i,
    input  logic [31:0] prf_rd_gen2_i,
    input  logic [31:0] prf_rd_gen3_i,
    output logic [3:0]  prf_rd_ready_o,
    output logic [3:0]  prf_rsp_valid_o,
    output logic [31:0] prf_rsp_gen0_o,
    output logic [31:0] prf_rsp_gen1_o,
    output logic [31:0] prf_rsp_gen2_o,
    output logic [31:0] prf_rsp_gen3_o,
    output logic [63:0] prf_rsp_data0_o,
    output logic [63:0] prf_rsp_data1_o,
    output logic [63:0] prf_rsp_data2_o,
    output logic [63:0] prf_rsp_data3_o,
    output logic [3:0]  prf_rsp_gen_mismatch_o,
    output logic [3:0]  prf_rsp_never_written_o,
    output logic [31:0] prf_wr_ctr_o,
    output logic [31:0] prf_rd_ctr_o,
    output logic [31:0] prf_mismatch_ctr_o,
    output logic [31:0] prf_invalid_ctr_o,

    // =========================================================================
    // 3. Recovery + Rename + Speculative Credit Ledger (u_recovery)
    // =========================================================================
    input  logic        rec_alloc_valid_i,
    input  logic [31:0] rec_alloc_rd_i,
    input  logic [31:0] rec_alloc_rob_gen_i,
    output logic        rec_alloc_accepted_o,
    output logic        rec_alloc_squashed_o,
    output logic        rec_alloc_new_valid_o,
    output logic [31:0] rec_alloc_new_tag_o,
    output logic [31:0] rec_alloc_new_gen_o,
    output logic        rec_alloc_old_valid_o,
    output logic [31:0] rec_alloc_old_tag_o,
    output logic [31:0] rec_alloc_old_gen_o,

    input  logic        rec_ckpt_valid_i,
    input  logic [31:0] rec_ckpt_rob_gen_i,
    output logic        rec_ckpt_accepted_o,
    output logic [31:0] rec_ckpt_depth_o,

    input  logic        rec_commit_valid_i,
    input  logic [31:0] rec_commit_rd_i,
    input  logic [31:0] rec_commit_tag_i,
    input  logic [31:0] rec_commit_gen_i,
    input  logic        rec_rob_retire_i,
    output logic        rec_commit_accepted_o,

    // Optional manual override for u_recovery.wb_* (default 0 = wired from u_wb)
    input  logic        rec_wb_override_i,
    input  logic        rec_wb_valid_i,
    input  logic [31:0] rec_wb_tag_i,
    input  logic [31:0] rec_wb_gen_i,
    output logic        rec_wb_accepted_o,
    output logic        rec_wb_stale_o,
    output logic        rec_wb_duplicate_o,

    input  logic        rec_free_valid_i,
    input  logic [31:0] rec_free_tag_i,
    input  logic [31:0] rec_free_gen_i,
    output logic        rec_free_accepted_o,
    output logic        rec_free_stale_o,
    output logic        rec_free_double_o,

    input  logic        rec_redirect0_valid_i,
    input  logic [31:0] rec_redirect0_rob_gen_i,
    input  logic [63:0] rec_redirect0_pc_i,
    input  logic        rec_redirect0_is_fault_i,
    input  logic        rec_redirect1_valid_i,
    input  logic [31:0] rec_redirect1_rob_gen_i,
    input  logic [63:0] rec_redirect1_pc_i,
    input  logic        rec_redirect1_is_fault_i,
    output logic        rec_redirect_taken_o,
    output logic [31:0] rec_redirect_taken_gen_o,
    output logic [63:0] rec_redirect_taken_pc_o,
    output logic        rec_redirect_taken_is_fault_o,
    output logic        rec_squash_o,
    output logic        rec_rob_flush_valid_o,

    input  logic        rec_cred_req_valid_i,
    input  logic [31:0] rec_cred_req_id_i,
    input  logic [31:0] rec_cred_req_rob_gen_i,
    output logic        rec_cred_req_ok_o,
    output logic        rec_cred_req_full_o,
    output logic        rec_cred_req_conflict_o,

    input  logic        rec_rsp_valid_i,
    input  logic [31:0] rec_rsp_id_i,
    input  logic [31:0] rec_rsp_epoch_i,
    output logic        rec_rsp_accepted_o,
    output logic        rec_rsp_dropped_stale_o,
    output logic        rec_rsp_dropped_dup_o,
    output logic        rec_rsp_dropped_orphan_o,
    output logic        rec_credit_return_o,
    output logic [31:0] rec_credits_outstanding_o,
    output logic [31:0] rec_epoch_o,
    output logic [31:0] rec_free_count_o,
    output logic [31:0] rec_restores_o,
    output logic [31:0] rec_credit_returns_o,
    output logic [31:0] rec_rsp_stale_o,

    // =========================================================================
    // 4. Reorder Buffer (u_rob)
    // =========================================================================
    input  logic        rob_alloc_valid0_i,
    input  logic [31:0] rob_alloc_tag0_i,
    input  logic [63:0] rob_alloc_pc0_i,
    input  logic [31:0] rob_alloc_num_uops0_i,
    input  logic        rob_alloc_exc0_i,
    input  logic        rob_alloc_open0_i,
    output logic        rob_alloc_ok0_o,
    output logic [31:0] rob_alloc_index0_o,
    output logic [31:0] rob_alloc_gen0_o,

    input  logic        rob_close_valid_i,
    input  logic [31:0] rob_close_index_i,
    input  logic [31:0] rob_close_gen_i,
    output logic        rob_close_ok_o,
    output logic        rob_close_stale_o,

    // Optional manual override for u_rob.cmp_* (default 0 = wired from u_wb)
    input  logic        rob_cmp_override_i,
    input  logic        rob_cmp_valid_i,
    input  logic [31:0] rob_cmp_index_i,
    input  logic [31:0] rob_cmp_gen_i,
    input  logic [31:0] rob_cmp_uop_i,
    input  logic        rob_cmp_exc_i,
    output logic        rob_cmp_accepted_o,
    output logic        rob_cmp_duplicate_o,
    output logic        rob_cmp_stale_o,
    output logic        rob_cmp_bad_uop_o,

    input  logic        rob_retire_req0_i,
    output logic        rob_retire_ack0_o,
    output logic        rob_head_valid0_o,
    output logic        rob_head_ready0_o,
    output logic        rob_head_complete0_o,
    output logic        rob_head_exc0_o,
    output logic [31:0] rob_head_index0_o,
    output logic [31:0] rob_head_gen0_o,
    output logic [31:0] rob_head_tag0_o,

    input  logic        rob_flush_valid_i,
    input  logic [31:0] rob_obs_index_i,
    output logic        rob_obs_valid_o,
    output logic [31:0] rob_obs_gen_o,
    output logic [31:0] rob_obs_tag_o,
    output logic [31:0] rob_obs_done_mask_o,
    output logic [31:0] rob_obs_done_cnt_o,
    output logic        rob_obs_exc_o,
    output logic [31:0] rob_occupied_o,
    output logic [31:0] rob_alloc_total_o,
    output logic [31:0] rob_retired_total_o,
    output logic [31:0] rob_squashed_total_o,
    output logic [31:0] rob_gen_counter_o,

    // =========================================================================
    // 5. Issue Queue (u_iq)
    // =========================================================================
    input  logic        iq_ins_valid_i,
    output logic        iq_ins_ready_o,
    input  logic [31:0] iq_ins_rob_index_i,
    input  logic [31:0] iq_ins_rob_gen_i,
    input  logic [31:0] iq_ins_uop_index_i,
    input  logic [31:0] iq_ins_src1_tag_i,
    input  logic [31:0] iq_ins_src1_gen_i,
    input  logic        iq_ins_src1_ready_i,
    input  logic [63:0] iq_ins_src1_val_i,
    input  logic [31:0] iq_ins_src2_tag_i,
    input  logic [31:0] iq_ins_src2_gen_i,
    input  logic        iq_ins_src2_ready_i,
    input  logic [63:0] iq_ins_src2_val_i,
    input  logic [31:0] iq_ins_dst_tag_i,
    input  logic [31:0] iq_ins_dst_gen_i,

    // Optional manual override for u_iq.wu_* (default 0 = wired from u_wb)
    input  logic        iq_wu_override_i,
    input  logic        iq_wu_valid_i,
    input  logic [31:0] iq_wu_tag_i,
    input  logic [31:0] iq_wu_gen_i,
    input  logic [63:0] iq_wu_val_i,

    input  logic        iq_grant_enable_i,
    output logic        iq_grant_valid_o,
    input  logic        iq_grant_ready_i,
    output logic [63:0] iq_grant_a_o,
    output logic [63:0] iq_grant_b_o,
    output logic [31:0] iq_grant_dst_tag_o,
    output logic [31:0] iq_grant_dst_gen_o,

    input  logic        iq_kill_valid_i,
    input  logic [31:0] iq_kill_rob_index_i,
    input  logic [31:0] iq_kill_rob_gen_i,
    input  logic        iq_kill_younger_i,

    output logic [31:0] iq_count_o,
    output logic        iq_full_o,
    output logic        iq_dst_conflict_o,
    output logic [31:0] iq_ins_total_o,
    output logic [31:0] iq_grant_total_o,
    output logic [31:0] iq_kill_total_o,
    output logic [31:0] iq_wu_matched_o,
    output logic [31:0] iq_wu_dup_o,
    output logic [31:0] iq_wu_stale_o,
    output logic [31:0] iq_wu_miss_o,

    // =========================================================================
    // 6. Remote Execution Link (u_rlink)
    // =========================================================================
    input  logic        rlink_req_valid_i,
    output logic        rlink_req_ready_o,
    input  logic [31:0] rlink_req_rob_index_i,
    input  logic [31:0] rlink_req_rob_gen_i,
    input  logic [31:0] rlink_req_uop_index_i,
    input  logic [31:0] rlink_req_dst_tag_i,
    input  logic [31:0] rlink_req_dst_gen_i,
    input  logic [63:0] rlink_req_s1_i,
    input  logic [63:0] rlink_req_s2_i,

    output logic        rlink_rem_req_valid_o,
    input  logic        rlink_rem_req_ready_i,
    output logic [31:0] rlink_rem_req_lid_o,
    output logic [31:0] rlink_rem_req_rob_index_o,
    output logic [31:0] rlink_rem_req_rob_gen_o,
    output logic [31:0] rlink_rem_req_uop_index_o,
    output logic [31:0] rlink_rem_req_dst_tag_o,
    output logic [31:0] rlink_rem_req_dst_gen_o,

    input  logic        rlink_rem_rsp_valid_i,
    output logic        rlink_rem_rsp_ready_o,
    input  logic [31:0] rlink_rem_rsp_lid_i,
    input  logic [31:0] rlink_rem_rsp_rob_index_i,
    input  logic [31:0] rlink_rem_rsp_rob_gen_i,
    input  logic [31:0] rlink_rem_rsp_uop_index_i,
    input  logic [31:0] rlink_rem_rsp_dst_tag_i,
    input  logic [31:0] rlink_rem_rsp_dst_gen_i,
    input  logic [63:0] rlink_rem_rsp_val_i,
    input  logic        rlink_rem_rsp_fault_i,

    output logic        rlink_rsp_valid_o,
    input  logic        rlink_rsp_ready_i,
    output logic [31:0] rlink_rsp_rob_index_o,
    output logic [31:0] rlink_rsp_rob_gen_o,
    output logic [31:0] rlink_rsp_uop_index_o,
    output logic [31:0] rlink_rsp_dst_tag_o,
    output logic [31:0] rlink_rsp_dst_gen_o,
    output logic [63:0] rlink_rsp_val_o,

    input  logic        rlink_kill_valid_i,
    input  logic [31:0] rlink_kill_rob_index_i,
    input  logic [31:0] rlink_kill_rob_gen_i,
    input  logic [31:0] rlink_kill_uop_index_i,
    input  logic        rlink_flush_valid_i,

    output logic [31:0] rlink_issued_ctr_o,
    output logic [31:0] rlink_returned_ctr_o,
    output logic [31:0] rlink_matched_ctr_o,
    output logic [31:0] rlink_killed_ctr_o,
    output logic [31:0] rlink_outstanding_o,
    output logic [31:0] rlink_stale_rsp_ctr_o,
    output logic [31:0] rlink_alias_rsp_ctr_o,
    output logic [31:0] rlink_delivered_ctr_o,

    // =========================================================================
    // 7. Resource-Ownership Reconfiguration FSM (u_owner)
    // =========================================================================
    input  logic        owner_ctrl_valid_i,
    input  logic [31:0] owner_ctrl_seq_i,
    output logic        owner_ctrl_ready_o,
    output logic        owner_ctrl_ok_o,
    output logic        owner_ctrl_dup_o,
    output logic        owner_ctrl_reject_o,

    input  logic        owner_ack_valid_i,
    output logic        owner_ack_req_o,
    output logic        owner_ack_ok_o,
    output logic        owner_ack_unexpected_o,

    input  logic        owner_uop_new_i,
    input  logic        owner_uop_done_i,
    input  logic        owner_res_new_i,
    input  logic        owner_res_done_i,
    input  logic        owner_crd_new_i,
    input  logic        owner_crd_done_i,

    output logic [31:0] owner_state_o,
    output logic        owner_stop_admit_o,
    output logic        owner_busy_o,
    output logic        owner_publish_o,
    output logic [31:0] owner_gen_o,
    output logic [31:0] owner_old_gen_o,
    output logic [31:0] owner_new_gen_o,
    output logic [31:0] owner_cnt_uop_o,
    output logic [31:0] owner_cnt_res_o,
    output logic [31:0] owner_cnt_crd_o,
    output logic [31:0] owner_drain_cycles_o,
    output logic        owner_drain_stall_o,
    output logic [31:0] owner_ctrl_ok_count_o,
    output logic [31:0] owner_ctrl_dup_count_o,
    output logic [31:0] owner_ctrl_reject_count_o,
    output logic [31:0] owner_ack_ok_count_o,
    output logic [31:0] owner_ack_unexpected_count_o,
    output logic [31:0] owner_admit_after_stop_count_o,
    output logic [31:0] owner_settle_unmatched_count_o,
    output logic [31:0] owner_publish_count_o,
    output logic [31:0] owner_abort_count_o,
    output logic [31:0] owner_drain_limit_o,

    // =========================================================================
    // 8. Atomic Multi-Resource Lease Allocator (u_lease)
    // =========================================================================
    input  logic [31:0] lease_req_valid_i,
    input  logic [31:0] lease_req_mask_i,
    output logic [31:0] lease_req_ready_o,
    output logic [31:0] lease_grant_id0_o,
    output logic [31:0] lease_grant_id1_o,
    output logic [31:0] lease_grant_id2_o,

    input  logic        lease_rel_valid_i,
    input  logic [31:0] lease_rel_id_i,
    output logic        lease_rel_ok_o,
    output logic        lease_rel_stale_o,
    output logic        lease_rel_repeat_o,
    output logic        lease_rel_after_cancel_o,

    input  logic        lease_can_valid_i,
    input  logic [31:0] lease_can_id_i,
    output logic        lease_can_ok_o,
    output logic        lease_can_stale_o,
    output logic        lease_can_repeat_o,
    output logic        lease_can_after_release_o,

    output logic [31:0] lease_occ_o,
    output logic [31:0] lease_live_mask_o,
    output logic [31:0] lease_live_count_o,
    output logic [31:0] lease_grant_count_o,
    output logic [31:0] lease_rel_ok_count_o,
    output logic [31:0] lease_can_ok_count_o,
    output logic [31:0] lease_rel_stale_count_o,
    output logic [31:0] lease_can_stale_count_o,

    // =========================================================================
    // 9. Dynamic Lane Borrowing Broker (u_lane)
    // =========================================================================
    input  logic        lane_req_valid_i,
    input  logic [4:0]  lane_req_quota_i,
    input  logic        lane_macro_live_i,
    input  logic        lane_macro_new_i,
    input  logic        lane_macro_done_i,
    input  logic        lane_elem_new_i,
    input  logic        lane_elem_done_i,
    input  logic        lane_wb_new_i,
    input  logic        lane_wb_done_i,
    input  logic        lane_ack_i,
    output logic [4:0]  lane_quota_o,
    output logic [4:0]  lane_req_quota_o,
    output logic        lane_stop_admit_o,
    output logic        lane_busy_o,
    output logic [7:0]  lane_gen_o,
    output logic [31:0] lane_publish_ctr_o,
    output logic [31:0] lane_ack_req_ctr_o,
    output logic [31:0] lane_ack_ctr_o,
    output logic [31:0] lane_req_mid_macro_ctr_o,
    output logic [31:0] lane_pub_mid_macro_ctr_o,
    output logic [31:0] lane_abort_ctr_o,

    // =========================================================================
    // 10. Credit-Bounded Result FIFO (u_rfifo)
    // =========================================================================
    input  logic        rfifo_p0_valid_i,
    output logic        rfifo_p0_ready_o,
    input  logic [31:0] rfifo_p0_rob_index_i,
    input  logic [31:0] rfifo_p0_rob_gen_i,
    input  logic [31:0] rfifo_p0_uop_index_i,
    input  logic [63:0] rfifo_p0_data_i,
    input  logic        rfifo_p0_exc_i,

    output logic        rfifo_c_valid_o,
    input  logic        rfifo_c_ready_i,
    output logic [31:0] rfifo_c_rob_index_o,
    output logic [31:0] rfifo_c_rob_gen_o,
    output logic [31:0] rfifo_c_uop_index_o,
    output logic [63:0] rfifo_c_data_o,
    output logic        rfifo_c_exc_o,

    input  logic        rfifo_kill_valid_i,
    input  logic        rfifo_kill_all_i,
    input  logic [31:0] rfifo_kill_rob_index_i,
    input  logic [31:0] rfifo_kill_rob_gen_i,

    output logic [31:0] rfifo_count_o,
    output logic [31:0] rfifo_push_ctr_o,
    output logic [31:0] rfifo_pop_ctr_o,
    output logic [31:0] rfifo_kill_ctr_o,
    output logic [31:0] rfifo_kill_offer_ctr_o,
    output logic [31:0] rfifo_kill_total_o
);

  // ---------------------------------------------------------------------------
  // Geometry constants (scoped inside module to prevent $unit collisions)
  // ---------------------------------------------------------------------------
  localparam int unsigned SOURCES     = 4;
  localparam int unsigned RET_LANES   = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
  localparam int unsigned ALLOC_LANES = mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH;
  localparam int unsigned TAG_W       = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
  localparam int unsigned PGEN_W      = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
  localparam int unsigned IGEN_W      = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
  localparam int unsigned IDX_W       = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
  localparam int unsigned RGEN_W      = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
  localparam int unsigned UOP_W       = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
  localparam int unsigned BANKS       = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
  localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO;
  localparam int unsigned ROB_CNT_W   = $clog2(MAX_UOPS + 1);
  localparam int unsigned ROB_OCC_W   = $clog2(ROB_ENTRIES + 1);
  localparam int unsigned FT_REC_ID_W    = 2 * IDX_W;
  localparam int unsigned FT_REC_EPOCH_W = IDX_W + 1;
  localparam int unsigned IQ_DEPTH    = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
  localparam int unsigned IQ_GRANTS   = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
  localparam int unsigned IQ_UOP_W    = IDX_W + RGEN_W + UOP_W;

  // ---------------------------------------------------------------------------
  // 1 & 2. Writeback Arbiter + PRF
  // ---------------------------------------------------------------------------
  mosaic_uop_pkg::wb_event_t wb_ev [0:SOURCES-1];
  logic [SOURCES-1:0] wb_prod_valid, wb_prod_ready;

  for (genvar s = 0; s < SOURCES; s++) begin : g_wb_src
    assign wb_prod_valid[s]      = wb_valid_i[s];
    assign wb_ready_o[s]         = wb_prod_ready[s];
    assign wb_ev[s].id.hart      = '0;
    assign wb_ev[s].id.rob_index = wb_rob_index_i[s][IDX_W-1:0];
    assign wb_ev[s].id.rob_gen   = wb_rob_gen_i[s][RGEN_W-1:0];
    assign wb_ev[s].id.uop_index = wb_uop_index_i[s][UOP_W-1:0];
    assign wb_ev[s].dst.tag      = wb_tag_i[s][TAG_W-1:0];
    assign wb_ev[s].dst.gen      = wb_gen_i[s][PGEN_W-1:0];
    assign wb_ev[s].dst.x0       = wb_x0_i[s];
    assign wb_ev[s].value_valid  = wb_value_valid_i[s];
    assign wb_ev[s].value        = wb_value_i[s];
    assign wb_ev[s].exc.valid    = wb_exc_valid_i[s];
    assign wb_ev[s].exc.cause    = '0;
    assign wb_ev[s].exc.tval     = '0;
    assign wb_ev[s].is_store     = wb_is_store_i[s];
    assign wb_ev[s].is_load      = wb_is_load_i[s];
  end

  logic [BANKS-1:0]        prf_wr_en;
  logic [BANKS-1:0]        prf_wr_gen_valid;
  logic [BANKS*TAG_W-1:0]  prf_wr_tag;
  logic [BANKS*PGEN_W-1:0] prf_wr_gen;
  logic [BANKS*XLEN-1:0]   prf_wr_data;

  logic                    wba_ren_wb_valid;
  logic [TAG_W-1:0]        wba_ren_wb_tag;
  logic [IGEN_W-1:0]       wba_ren_wb_gen;
  logic                    rec_wb_accepted, rec_wb_stale, rec_wb_duplicate;

  logic                    wba_rob_cmp_valid;
  logic [IDX_W-1:0]        wba_rob_cmp_index;
  logic [RGEN_W-1:0]       wba_rob_cmp_gen;
  logic [UOP_W-1:0]        wba_rob_cmp_uop;
  logic                    wba_rob_cmp_exc;
  logic                    rob_cmp_accepted, rob_cmp_duplicate, rob_cmp_stale, rob_cmp_bad_uop;

  logic                    wba_wu_valid;
  logic [TAG_W-1:0]        wba_wu_tag;
  logic [IGEN_W-1:0]       wba_wu_gen;
  logic [XLEN-1:0]         wba_wu_val;

  logic [3*TAG_W-1:0]      wb_q_tag;
  logic [3*IGEN_W-1:0]     wb_q_gen;
  assign wb_q_tag = {wb_q_tag2_i[TAG_W-1:0], wb_q_tag1_i[TAG_W-1:0], wb_q_tag0_i[TAG_W-1:0]};
  assign wb_q_gen = {wb_q_gen2_i[IGEN_W-1:0], wb_q_gen1_i[IGEN_W-1:0], wb_q_gen0_i[IGEN_W-1:0]};

  logic [IDX_W-1:0] stash_rd [0:RET_LANES-1];
  logic             stash_valid [0:RET_LANES-1];
  logic [XLEN-1:0]  stash_value [0:RET_LANES-1];
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_stash_tie
    assign stash_rd[lane] = '0;
  end

  logic [31:0] wb_collision_ctr_unused, wb_drop_ctr_unused, wb_wide_gen_ctr_unused;
  logic [31:0] wb_rob_bad_ctr_unused, wb_store_ctr_unused, wb_load_ctr_unused;
  logic        wb_pub_valid_unused;
  logic [IDX_W-1:0]  wb_pub_index_unused;
  logic [RGEN_W-1:0] wb_pub_gen_unused;
  logic [XLEN-1:0]   wb_pub_value_unused;

  mosaic_wb_arbiter #(
      .RET_LANES (RET_LANES),
      .SOURCES   (SOURCES)
  ) u_wb (
      .clk               (clk),
      .rst               (rst),
      .prod_valid        (wb_prod_valid),
      .prod_ready        (wb_prod_ready),
      .prod_ev           (wb_ev),
      .prf_wr_en         (prf_wr_en),
      .prf_wr_gen_valid  (prf_wr_gen_valid),
      .prf_wr_tag        (prf_wr_tag),
      .prf_wr_gen        (prf_wr_gen),
      .prf_wr_data       (prf_wr_data),
      .ren_wb_valid      (wba_ren_wb_valid),
      .ren_wb_tag        (wba_ren_wb_tag),
      .ren_wb_gen        (wba_ren_wb_gen),
      .ren_wb_accepted   (rec_wb_accepted),
      .ren_wb_stale      (rec_wb_stale),
      .ren_wb_duplicate  (rec_wb_duplicate),
      .rob_cmp_valid     (wba_rob_cmp_valid),
      .rob_cmp_index     (wba_rob_cmp_index),
      .rob_cmp_gen       (wba_rob_cmp_gen),
      .rob_cmp_uop       (wba_rob_cmp_uop),
      .rob_cmp_exc       (wba_rob_cmp_exc),
      .rob_cmp_accepted  (rob_cmp_accepted),
      .rob_cmp_duplicate (rob_cmp_duplicate),
      .rob_cmp_stale     (rob_cmp_stale),
      .rob_cmp_bad_uop   (rob_cmp_bad_uop),
      .wu_valid          (wba_wu_valid),
      .wu_tag            (wba_wu_tag),
      .wu_gen            (wba_wu_gen),
      .wu_val            (wba_wu_val),
      .q_valid           (wb_q_valid_i),
      .q_tag             (wb_q_tag),
      .q_gen             (wb_q_gen),
      .q_written         (wb_q_written_o),
      .stash_rd          (stash_rd),
      .stash_valid       (stash_valid),
      .stash_value       (stash_value),
      .o_wr_ctr          (wb_wr_ctr_o),
      .o_wake_ctr        (wb_wake_ctr_o),
      .o_stale_ctr       (wb_stale_ctr_o),
      .o_dup_ctr         (wb_dup_ctr_o),
      .o_rob_stale_ctr   (wb_rob_stale_ctr_o),
      .o_rob_dup_ctr     (wb_rob_dup_ctr_o),
      .o_rob_ok_ctr      (wb_rob_ok_ctr_o),
      .o_collision_ctr   (wb_collision_ctr_unused),
      .o_drop_ctr        (wb_drop_ctr_unused),
      .o_pub_ctr         (wb_pub_ctr_o),
      .o_wide_gen_ctr    (wb_wide_gen_ctr_unused),
      .o_rob_bad_ctr     (wb_rob_bad_ctr_unused),
      .o_store_ctr       (wb_store_ctr_unused),
      .o_load_ctr        (wb_load_ctr_unused),
      .o_pub_valid       (wb_pub_valid_unused),
      .o_pub_index       (wb_pub_index_unused),
      .o_pub_gen         (wb_pub_gen_unused),
      .o_pub_value       (wb_pub_value_unused),
      .ren_wb1_valid     (),
      .ren_wb1_tag       (),
      .ren_wb1_gen       (),
      .rob_cmp1_valid    (),
      .rob_cmp1_index    (),
      .rob_cmp1_gen      (),
      .rob_cmp1_uop      (),
      .rob_cmp1_exc      (),
      .wu1_valid         (),
      .wu1_tag           (),
      .wu1_gen           (),
      .wu1_val           (),
      .o_pub1_valid      (),
      .o_pub1_index      (),
      .o_pub1_gen        (),
      .o_pub1_value      (),
      .ren_wbx_valid     (),
      .ren_wbx_tag       (),
      .ren_wbx_gen       (),
      .rob_cmpx_valid    (),
      .rob_cmpx_index    (),
      .rob_cmpx_gen      (),
      .rob_cmpx_uop      (),
      .rob_cmpx_exc      (),
      .wux_valid         (),
      .wux_tag           (),
      .wux_gen           (),
      .wux_val           (),
      .o_pubx_valid      (),
      .o_pubx_index      (),
      .o_pubx_gen        (),
      .o_pubx_value      (),
      .qx_written_o      ()
  );

  assign wb_wu_valid_o = wba_wu_valid;
  assign wb_wu_tag_o   = {{(32-TAG_W){1'b0}}, wba_wu_tag};
  assign wb_wu_gen_o   = {{(32-IGEN_W){1'b0}}, wba_wu_gen};
  assign wb_wu_val_o   = wba_wu_val;

  logic [BANKS*TAG_W-1:0]  prf_rd_tag_bus;
  logic [BANKS*PGEN_W-1:0] prf_rd_gen_bus;
  logic [BANKS*TAG_W-1:0]  prf_rsp_tag_bus;
  logic [BANKS*PGEN_W-1:0] prf_rsp_gen_bus;
  logic [BANKS*XLEN-1:0]   prf_rsp_data_bus;
  logic [31:0]             prf_conflict_ctr_unused;
  logic                    prf_busy_unused;

  assign prf_rd_tag_bus = {
    prf_rd_tag3_i[TAG_W-1:0],
    prf_rd_tag2_i[TAG_W-1:0],
    prf_rd_tag1_i[TAG_W-1:0],
    prf_rd_tag0_i[TAG_W-1:0]
  };
  assign prf_rd_gen_bus = {
    prf_rd_gen3_i[PGEN_W-1:0],
    prf_rd_gen2_i[PGEN_W-1:0],
    prf_rd_gen1_i[PGEN_W-1:0],
    prf_rd_gen0_i[PGEN_W-1:0]
  };

  mosaic_prf u_prf (
      .clk_i               (clk),
      .rst_i               (rst),
      .wr_en_i             (prf_wr_en),
      .wr_gen_valid_i      (prf_wr_gen_valid),
      .wr_tag_i            (prf_wr_tag),
      .wr_gen_i            (prf_wr_gen),
      .wr_data_i           (prf_wr_data),
      .rd_valid_i          (prf_rd_valid_i),
      .rd_ready_o          (prf_rd_ready_o),
      .rd_tag_i            (prf_rd_tag_bus),
      .rd_gen_i            (prf_rd_gen_bus),
      .rsp_valid_o         (prf_rsp_valid_o),
      .rsp_tag_o           (prf_rsp_tag_bus),
      .rsp_gen_o           (prf_rsp_gen_bus),
      .rsp_data_o          (prf_rsp_data_bus),
      .rsp_gen_mismatch_o  (prf_rsp_gen_mismatch_o),
      .rsp_never_written_o (prf_rsp_never_written_o),
      .rd2_ready_o         (),
      .rsp2_valid_o        (),
      .rsp2_tag_o          (),
      .rsp2_gen_o          (),
      .rsp2_data_o         (),
      .rsp2_gen_mismatch_o (),
      .rsp2_never_written_o(),
      .o_wr_ctr            (prf_wr_ctr_o),
      .o_rd_ctr            (prf_rd_ctr_o),
      .o_conflict_ctr      (prf_conflict_ctr_unused),
      .o_mismatch_ctr      (prf_mismatch_ctr_o),
      .o_invalid_ctr       (prf_invalid_ctr_o),
      .o_busy              (prf_busy_unused)
  );

  assign prf_rsp_gen0_o  = {{(32-PGEN_W){1'b0}}, prf_rsp_gen_bus[0*PGEN_W +: PGEN_W]};
  assign prf_rsp_gen1_o  = {{(32-PGEN_W){1'b0}}, prf_rsp_gen_bus[1*PGEN_W +: PGEN_W]};
  assign prf_rsp_gen2_o  = {{(32-PGEN_W){1'b0}}, prf_rsp_gen_bus[2*PGEN_W +: PGEN_W]};
  assign prf_rsp_gen3_o  = {{(32-PGEN_W){1'b0}}, prf_rsp_gen_bus[3*PGEN_W +: PGEN_W]};
  assign prf_rsp_data0_o = prf_rsp_data_bus[0*XLEN +: XLEN];
  assign prf_rsp_data1_o = prf_rsp_data_bus[1*XLEN +: XLEN];
  assign prf_rsp_data2_o = prf_rsp_data_bus[2*XLEN +: XLEN];
  assign prf_rsp_data3_o = prf_rsp_data_bus[3*XLEN +: XLEN];

  // ---------------------------------------------------------------------------
  // 3. Recovery + Rename + Speculative Credit Ledger
  // ---------------------------------------------------------------------------
  logic                  rec_wb_valid_mux;
  logic [TAG_W-1:0]      rec_wb_tag_mux;
  logic [IGEN_W-1:0]     rec_wb_gen_mux;

  assign rec_wb_valid_mux = rec_wb_override_i ? rec_wb_valid_i              : wba_ren_wb_valid;
  assign rec_wb_tag_mux   = rec_wb_override_i ? rec_wb_tag_i[TAG_W-1:0]     : wba_ren_wb_tag;
  assign rec_wb_gen_mux   = rec_wb_override_i ? rec_wb_gen_i[IGEN_W-1:0]    : wba_ren_wb_gen;

  logic [TAG_W-1:0]      rec_alloc_new_tag, rec_alloc_old_tag;
  logic [IGEN_W-1:0]     rec_alloc_new_gen, rec_alloc_old_gen;
  logic [3:0]            rec_ckpt_depth;
  logic [FT_REC_ID_W-1:0]   rec_redirect_taken_gen;
  logic [4:0]            rec_credits_outstanding;
  logic [FT_REC_EPOCH_W-1:0] rec_epoch;
  logic [TAG_W:0]        rec_free_count;

  mosaic_recovery u_recovery (
      .clk                    (clk),
      .rst                    (rst),
      .alloc_valid            (rec_alloc_valid_i),
      .alloc_rd               (rec_alloc_rd_i[4:0]),
      .alloc_rob_gen          (rec_alloc_rob_gen_i[FT_REC_ID_W-1:0]),
      .alloc_gen_regress      (),
      .alloc_accepted         (rec_alloc_accepted_o),
      .alloc_squashed         (rec_alloc_squashed_o),
      .alloc_exhausted        (),
      .alloc_is_x0            (),
      .alloc_new_valid        (rec_alloc_new_valid_o),
      .alloc_new_tag          (rec_alloc_new_tag),
      .alloc_new_gen          (rec_alloc_new_gen),
      .alloc_old_valid        (rec_alloc_old_valid_o),
      .alloc_old_tag          (rec_alloc_old_tag),
      .alloc_old_gen          (rec_alloc_old_gen),
      .alloc_journal_full     (),
      .journal_overflow       (),
      .ckpt_valid             (rec_ckpt_valid_i),
      .ckpt_rob_gen           (rec_ckpt_rob_gen_i[FT_REC_ID_W-1:0]),
      .ckpt_accepted          (rec_ckpt_accepted_o),
      .ckpt_refused           (),
      .o_ckpt_depth           (rec_ckpt_depth),
      .commit_valid           (rec_commit_valid_i),
      .commit_rd              (rec_commit_rd_i[4:0]),
      .commit_tag             (rec_commit_tag_i[TAG_W-1:0]),
      .commit_gen             (rec_commit_gen_i[IGEN_W-1:0]),
      .commit_accepted        (rec_commit_accepted_o),
      .commit_x0_dropped      (),
      .rob_retire             (rec_rob_retire_i),
      .wb_valid               (rec_wb_valid_mux),
      .wb_tag                 (rec_wb_tag_mux),
      .wb_gen                 (rec_wb_gen_mux),
      .wb_accepted            (rec_wb_accepted),
      .wb_stale               (rec_wb_stale),
      .wb_duplicate           (rec_wb_duplicate),
      .free_valid             (rec_free_valid_i),
      .free_tag               (rec_free_tag_i[TAG_W-1:0]),
      .free_gen               (rec_free_gen_i[IGEN_W-1:0]),
      .free_accepted          (rec_free_accepted_o),
      .free_stale             (rec_free_stale_o),
      .free_double            (rec_free_double_o),
      .redirect0_valid        (rec_redirect0_valid_i),
      .redirect0_rob_gen      (rec_redirect0_rob_gen_i[FT_REC_ID_W-1:0]),
      .redirect0_pc           (rec_redirect0_pc_i),
      .redirect0_is_fault     (rec_redirect0_is_fault_i),
      .redirect1_valid        (rec_redirect1_valid_i),
      .redirect1_rob_gen      (rec_redirect1_rob_gen_i[FT_REC_ID_W-1:0]),
      .redirect1_pc           (rec_redirect1_pc_i),
      .redirect1_is_fault     (rec_redirect1_is_fault_i),
      .redirect_taken         (rec_redirect_taken_o),
      .redirect_taken_gen     (rec_redirect_taken_gen),
      .redirect_taken_pc      (rec_redirect_taken_pc_o),
      .redirect_taken_is_fault(rec_redirect_taken_is_fault_o),
      .redirect_stale         (),
      .redirect_killed        (),
      .o_rdq_depth            (),
      .o_redirect_src         (),
      .squash                 (rec_squash_o),
      .retire_block           (),
      .rob_flush_valid        (rec_rob_flush_valid_o),
      .o_rob_flush_from_valid (),
      .o_rob_flush_from       (),
      .o_restore_ckpt         (),
      .cred_req_valid         (rec_cred_req_valid_i),
      .cred_req_id            (rec_cred_req_id_i[3:0]),
      .cred_req_conflict      (rec_cred_req_conflict_o),
      .cred_req_rob_gen       (rec_cred_req_rob_gen_i[FT_REC_ID_W-1:0]),
      .cred_req_ok            (rec_cred_req_ok_o),
      .cred_req_full          (rec_cred_req_full_o),
      .rsp_valid              (rec_rsp_valid_i),
      .rsp_id                 (rec_rsp_id_i[3:0]),
      .rsp_epoch              (rec_rsp_epoch_i[FT_REC_EPOCH_W-1:0]),
      .rsp_accepted           (rec_rsp_accepted_o),
      .rsp_dropped_stale      (rec_rsp_dropped_stale_o),
      .rsp_dropped_dup        (rec_rsp_dropped_dup_o),
      .rsp_dropped_orphan     (rec_rsp_dropped_orphan_o),
      .credit_return          (rec_credit_return_o),
      .credits_outstanding    (rec_credits_outstanding),
      .o_epoch                (rec_epoch),
      .free_count             (rec_free_count),
      .dbg_free_mask          (),
      .dbg_gen_valid          (),
      .dbg_wb_done            (),
      .dbg_tag_gen            (),
      .dbg_spec_map           (),
      .dbg_cmt_map            (),
      .dbg_tail               (),
      .dbg_alloc_ptr          (),
      .dbg_j_len              (),
      .dbg_ckpt_valid         (),
      .dbg_ckpt_jmark         (),
      .dbg_ckpt_gen           (),
      .dbg_ckpt_tail          (),
      .dbg_ckpt_alloc_ptr     (),
      .dbg_ckpt_epoch         (),
      .dbg_inexact            (),
      .o_journal_entries      (),
      .o_restores             (rec_restores_o),
      .o_ckpt_taken           (),
      .o_credit_returns       (rec_credit_returns_o),
      .o_rsp_stale            (rec_rsp_stale_o),
      .o_prf_entries_o        (),
      .o_tag_w_o              (),
      .o_gen_w_o              (),
      .o_arch_regs_o          (),
      .o_rob_entries_o        (),
      .o_rob_index_w_o        (),
      .o_id_w_o               (),
      .o_ckpt_depth_w_o       (),
      .o_rdq_depth_w_o        (),
      .o_cred_w_o             (),
      .o_epoch_w_o            (),
      .o_cnt_w_o              (),
      .o_map_w_o              ()
  );

  assign rec_alloc_new_tag_o       = {{(32-TAG_W){1'b0}}, rec_alloc_new_tag};
  assign rec_alloc_new_gen_o       = {{(32-IGEN_W){1'b0}}, rec_alloc_new_gen};
  assign rec_alloc_old_tag_o       = {{(32-TAG_W){1'b0}}, rec_alloc_old_tag};
  assign rec_alloc_old_gen_o       = {{(32-IGEN_W){1'b0}}, rec_alloc_old_gen};
  assign rec_ckpt_depth_o          = {28'd0, rec_ckpt_depth};
  assign rec_wb_accepted_o         = rec_wb_accepted;
  assign rec_wb_stale_o            = rec_wb_stale;
  assign rec_wb_duplicate_o        = rec_wb_duplicate;
  assign rec_redirect_taken_gen_o  = {{(32-FT_REC_ID_W){1'b0}}, rec_redirect_taken_gen};
  assign rec_credits_outstanding_o = {27'd0, rec_credits_outstanding};
  assign rec_epoch_o               = {{(32-FT_REC_EPOCH_W){1'b0}}, rec_epoch};
  assign rec_free_count_o          = {{(32-TAG_W-1){1'b0}}, rec_free_count};

  // ---------------------------------------------------------------------------
  // 4. Reorder Buffer (u_rob)
  // ---------------------------------------------------------------------------
  logic               rob_alloc_valid    [0:ALLOC_LANES-1];
  logic [TAG_W-1:0]   rob_alloc_tag      [0:ALLOC_LANES-1];
  logic [XLEN-1:0]    rob_alloc_pc       [0:ALLOC_LANES-1];
  logic [ROB_CNT_W-1:0] rob_alloc_num_uops [0:ALLOC_LANES-1];
  logic               rob_alloc_exc      [0:ALLOC_LANES-1];
  logic               rob_alloc_open     [0:ALLOC_LANES-1];
  logic               rob_alloc_ok       [0:ALLOC_LANES-1];
  logic               rob_alloc_refused  [0:ALLOC_LANES-1];
  logic               rob_alloc_bad_uops [0:ALLOC_LANES-1];
  logic [IDX_W-1:0]   rob_alloc_index    [0:ALLOC_LANES-1];
  logic [RGEN_W-1:0]  rob_alloc_gen      [0:ALLOC_LANES-1];

  assign rob_alloc_valid[0]    = rob_alloc_valid0_i;
  assign rob_alloc_tag[0]      = rob_alloc_tag0_i[TAG_W-1:0];
  assign rob_alloc_pc[0]       = rob_alloc_pc0_i;
  assign rob_alloc_num_uops[0] = rob_alloc_num_uops0_i[ROB_CNT_W-1:0];
  assign rob_alloc_exc[0]      = rob_alloc_exc0_i;
  assign rob_alloc_open[0]     = rob_alloc_open0_i;
  for (genvar lane = 1; lane < ALLOC_LANES; lane++) begin : g_rob_alloc_tie
    assign rob_alloc_valid[lane]    = 1'b0;
    assign rob_alloc_tag[lane]      = '0;
    assign rob_alloc_pc[lane]       = '0;
    assign rob_alloc_num_uops[lane] = '0;
    assign rob_alloc_exc[lane]      = 1'b0;
    assign rob_alloc_open[lane]     = 1'b0;
  end

  logic               rob_retire_req   [0:RET_LANES-1];
  logic               rob_retire_ack   [0:RET_LANES-1];
  logic               rob_head_valid   [0:RET_LANES-1];
  logic               rob_head_ready   [0:RET_LANES-1];
  logic               rob_head_replay  [0:RET_LANES-1];
  logic               rob_head_complete[0:RET_LANES-1];
  logic               rob_head_exc     [0:RET_LANES-1];
  logic               rob_head_closed  [0:RET_LANES-1];
  logic [IDX_W-1:0]   rob_head_index   [0:RET_LANES-1];
  logic [RGEN_W-1:0]  rob_head_gen     [0:RET_LANES-1];
  logic [TAG_W-1:0]   rob_head_tag     [0:RET_LANES-1];
  logic [XLEN-1:0]    rob_head_pc      [0:RET_LANES-1];
  logic [ROB_CNT_W-1:0] rob_head_num_uops [0:RET_LANES-1];
  logic [MAX_UOPS-1:0]  rob_head_done_mask[0:RET_LANES-1];
  logic [ROB_CNT_W-1:0] rob_head_done_cnt [0:RET_LANES-1];

  assign rob_retire_req[0] = rob_retire_req0_i;
  for (genvar lane = 1; lane < RET_LANES; lane++) begin : g_rob_ret_tie
    assign rob_retire_req[lane] = 1'b0;
  end

  logic               rob_cmp_valid_mux;
  logic [IDX_W-1:0]   rob_cmp_index_mux;
  logic [RGEN_W-1:0]  rob_cmp_gen_mux;
  logic [UOP_W-1:0]   rob_cmp_uop_mux;
  logic               rob_cmp_exc_mux;

  assign rob_cmp_valid_mux = rob_cmp_override_i ? rob_cmp_valid_i           : wba_rob_cmp_valid;
  assign rob_cmp_index_mux = rob_cmp_override_i ? rob_cmp_index_i[IDX_W-1:0]: wba_rob_cmp_index;
  assign rob_cmp_gen_mux   = rob_cmp_override_i ? rob_cmp_gen_i[RGEN_W-1:0] : wba_rob_cmp_gen;
  assign rob_cmp_uop_mux   = rob_cmp_override_i ? rob_cmp_uop_i[UOP_W-1:0]  : wba_rob_cmp_uop;
  assign rob_cmp_exc_mux   = rob_cmp_override_i ? rob_cmp_exc_i             : wba_rob_cmp_exc;

  logic [RGEN_W-1:0]    rob_obs_gen;
  logic [TAG_W-1:0]     rob_obs_tag;
  logic [MAX_UOPS-1:0]  rob_obs_done_mask;
  logic [ROB_CNT_W-1:0] rob_obs_done_cnt;
  logic [ROB_OCC_W-1:0] rob_occupied;

  mosaic_rob u_rob (
      .clk             (clk),
      .rst             (rst),
      .alloc_valid     (rob_alloc_valid),
      .alloc_tag       (rob_alloc_tag),
      .alloc_pc        (rob_alloc_pc),
      .alloc_num_uops  (rob_alloc_num_uops),
      .alloc_exc       (rob_alloc_exc),
      .alloc_open      (rob_alloc_open),
      .alloc_ok        (rob_alloc_ok),
      .alloc_refused   (rob_alloc_refused),
      .alloc_full      (),
      .alloc_bad_uops  (rob_alloc_bad_uops),
      .alloc_index     (rob_alloc_index),
      .alloc_gen       (rob_alloc_gen),
      .close_valid     (rob_close_valid_i),
      .close_index     (rob_close_index_i[IDX_W-1:0]),
      .close_gen       (rob_close_gen_i[RGEN_W-1:0]),
      .close_ok        (rob_close_ok_o),
      .close_stale     (rob_close_stale_o),
      .cmp_valid       (rob_cmp_valid_mux),
      .cmp_index       (rob_cmp_index_mux),
      .cmp_gen         (rob_cmp_gen_mux),
      .cmp_uop         (rob_cmp_uop_mux),
      .cmp_exc         (rob_cmp_exc_mux),
      .cmp_accepted    (rob_cmp_accepted),
      .cmp_duplicate   (rob_cmp_duplicate),
      .cmp_stale       (rob_cmp_stale),
      .cmp_bad_uop     (rob_cmp_bad_uop),
      .cmp1_valid      (1'b0),
      .cmp1_index      ('0),
      .cmp1_gen        ('0),
      .cmp1_uop        ('0),
      .cmp1_exc        (1'b0),
      .cmp1_accepted   (),
      .cmp1_duplicate  (),
      .cmp1_stale      (),
      .cmp1_bad_uop    (),
      .cmpx_accepted   (),
      .cmpx_duplicate  (),
      .cmpx_stale      (),
      .cmpx_bad_uop    (),
      .retire_req      (rob_retire_req),
      .retire_ack      (rob_retire_ack),
      .head_valid      (rob_head_valid),
      .head_ready      (rob_head_ready),
      .head_replay     (rob_head_replay),
      .head_complete   (rob_head_complete),
      .head_exc        (rob_head_exc),
      .head_closed     (rob_head_closed),
      .head_index      (rob_head_index),
      .head_gen        (rob_head_gen),
      .head_tag        (rob_head_tag),
      .head_pc         (rob_head_pc),
      .head_num_uops   (rob_head_num_uops),
      .head_done_mask  (rob_head_done_mask),
      .head_done_cnt   (rob_head_done_cnt),
      .flush_valid     (rob_flush_valid_i),
      .obs_index       (rob_obs_index_i[IDX_W-1:0]),
      .obs_valid       (rob_obs_valid_o),
      .obs_gen         (rob_obs_gen),
      .obs_tag         (rob_obs_tag),
      .obs_pc          (),
      .obs_num_uops    (),
      .obs_done_mask   (rob_obs_done_mask),
      .obs_done_cnt    (rob_obs_done_cnt),
      .obs_exc         (rob_obs_exc_o),
      .obs_closed      (),
      .rd_index_i      ('0),
      .rd_pc_o         (),
      .o_head_ptr      (),
      .o_alloc_ptr     (),
      .o_occupied      (rob_occupied),
      .o_free          (),
      .o_alloc_total   (rob_alloc_total_o),
      .o_retired_total (rob_retired_total_o),
      .o_squashed_total(rob_squashed_total_o),
      .o_gen_counter   (rob_gen_counter_o)
  );

  assign rob_alloc_ok0_o      = rob_alloc_ok[0];
  assign rob_alloc_index0_o   = {{(32-IDX_W){1'b0}}, rob_alloc_index[0]};
  assign rob_alloc_gen0_o     = {{(32-RGEN_W){1'b0}}, rob_alloc_gen[0]};
  assign rob_cmp_accepted_o   = rob_cmp_accepted;
  assign rob_cmp_duplicate_o  = rob_cmp_duplicate;
  assign rob_cmp_stale_o      = rob_cmp_stale;
  assign rob_cmp_bad_uop_o    = rob_cmp_bad_uop;
  assign rob_retire_ack0_o    = rob_retire_ack[0];
  assign rob_head_valid0_o    = rob_head_valid[0];
  assign rob_head_ready0_o    = rob_head_ready[0];
  assign rob_head_complete0_o = rob_head_complete[0];
  assign rob_head_exc0_o      = rob_head_exc[0];
  assign rob_head_index0_o    = {{(32-IDX_W){1'b0}}, rob_head_index[0]};
  assign rob_head_gen0_o      = {{(32-RGEN_W){1'b0}}, rob_head_gen[0]};
  assign rob_head_tag0_o      = {{(32-TAG_W){1'b0}}, rob_head_tag[0]};
  assign rob_obs_gen_o        = {{(32-RGEN_W){1'b0}}, rob_obs_gen};
  assign rob_obs_tag_o        = {{(32-TAG_W){1'b0}}, rob_obs_tag};
  assign rob_obs_done_mask_o  = {{(32-MAX_UOPS){1'b0}}, rob_obs_done_mask};
  assign rob_obs_done_cnt_o   = {{(32-ROB_CNT_W){1'b0}}, rob_obs_done_cnt};
  assign rob_occupied_o       = {{(32-ROB_OCC_W){1'b0}}, rob_occupied};

  // ---------------------------------------------------------------------------
  // 5. Issue Queue (u_iq)
  // ---------------------------------------------------------------------------
  logic [IQ_UOP_W-1:0]          iq_ins_uop;
  mosaic_uop_pkg::uop_meta_t    iq_ins_meta;
  logic                         iq_wu_valid_mux;
  logic [TAG_W-1:0]             iq_wu_tag_mux;
  logic [IGEN_W-1:0]            iq_wu_gen_mux;
  logic [XLEN-1:0]              iq_wu_val_mux;

  assign iq_ins_uop = {
    iq_ins_rob_index_i[IDX_W-1:0],
    iq_ins_rob_gen_i[RGEN_W-1:0],
    iq_ins_uop_index_i[UOP_W-1:0]
  };
  assign iq_ins_meta = '0;

  assign iq_wu_valid_mux = iq_wu_override_i ? iq_wu_valid_i           : wba_wu_valid;
  assign iq_wu_tag_mux   = iq_wu_override_i ? iq_wu_tag_i[TAG_W-1:0]  : wba_wu_tag;
  assign iq_wu_gen_mux   = iq_wu_override_i ? iq_wu_gen_i[IGEN_W-1:0] : wba_wu_gen;
  assign iq_wu_val_mux   = iq_wu_override_i ? iq_wu_val_i             : wba_wu_val;

  logic [IQ_GRANTS-1:0]       iq_grant_enable, iq_grant_valid, iq_grant_ready;
  logic [IQ_UOP_W-1:0]        iq_grant_uop     [IQ_GRANTS];
  mosaic_uop_pkg::uop_meta_t  iq_grant_meta    [IQ_GRANTS];
  logic [XLEN-1:0]            iq_grant_imm     [IQ_GRANTS];
  logic [XLEN-1:0]            iq_grant_a       [IQ_GRANTS];
  logic [XLEN-1:0]            iq_grant_b       [IQ_GRANTS];
  logic [XLEN-1:0]            iq_grant_c       [IQ_GRANTS];
  logic [TAG_W-1:0]           iq_grant_dst_tag [IQ_GRANTS];
  logic [IGEN_W-1:0]          iq_grant_dst_gen [IQ_GRANTS];
  logic [$clog2(IQ_DEPTH)-1:0] iq_grant_index  [IQ_GRANTS];
  logic [$clog2(IQ_DEPTH+1)-1:0] iq_count;

  assign iq_grant_enable[0] = iq_grant_enable_i;
  assign iq_grant_ready[0]  = iq_grant_ready_i;
  for (genvar g = 1; g < IQ_GRANTS; g++) begin : g_iq_grant_tie
    assign iq_grant_enable[g] = 1'b0;
    assign iq_grant_ready[g]  = 1'b0;
  end

  mosaic_iq u_iq (
      .clk            (clk),
      .rst            (rst),
      .ins_valid      (iq_ins_valid_i),
      .ins_ready      (iq_ins_ready_o),
      .ins_uop        (iq_ins_uop),
      .ins_meta       (iq_ins_meta),
      .ins_imm        (64'd0),
      .ins_src1_tag   (iq_ins_src1_tag_i[TAG_W-1:0]),
      .ins_src1_gen   (iq_ins_src1_gen_i[IGEN_W-1:0]),
      .ins_src1_ready (iq_ins_src1_ready_i),
      .ins_src1_val   (iq_ins_src1_val_i),
      .ins_src2_tag   (iq_ins_src2_tag_i[TAG_W-1:0]),
      .ins_src2_gen   (iq_ins_src2_gen_i[IGEN_W-1:0]),
      .ins_src2_ready (iq_ins_src2_ready_i),
      .ins_src2_val   (iq_ins_src2_val_i),
      .ins_src3_tag   ('0),
      .ins_src3_gen   ('0),
      .ins_src3_ready (1'b1),
      .ins_src3_val   (64'd0),
      .ins_dst_tag    (iq_ins_dst_tag_i[TAG_W-1:0]),
      .ins_dst_gen    (iq_ins_dst_gen_i[IGEN_W-1:0]),
      .ins1_ready     (),
      .wu_valid       (iq_wu_valid_mux),
      .wu_tag         (iq_wu_tag_mux),
      .wu_gen         (iq_wu_gen_mux),
      .wu_val         (iq_wu_val_mux),
      .wu2_valid      (1'b0),
      .wu2_tag        ('0),
      .wu2_gen        ('0),
      .wu2_val        ('0),
      .wu3_valid      (1'b0),
      .wu3_tag        ('0),
      .wu3_gen        ('0),
      .wu3_val        ('0),
      .grant_enable   (iq_grant_enable),
      .grant_valid    (iq_grant_valid),
      .grant_ready    (iq_grant_ready),
      .grant_uop      (iq_grant_uop),
      .grant_meta     (iq_grant_meta),
      .grant_imm      (iq_grant_imm),
      .grant_a        (iq_grant_a),
      .grant_b        (iq_grant_b),
      .grant_c        (iq_grant_c),
      .grant_dst_tag  (iq_grant_dst_tag),
      .grant_dst_gen  (iq_grant_dst_gen),
      .grant_index    (iq_grant_index),
      .kill_valid     (iq_kill_valid_i),
      .kill_rob_index (iq_kill_rob_index_i[IDX_W-1:0]),
      .kill_rob_gen   (iq_kill_rob_gen_i[RGEN_W-1:0]),
      .kill_younger   (iq_kill_younger_i),
      .o_occupied     (),
      .o_count        (iq_count),
      .o_full         (iq_full_o),
      .o_dst_conflict (iq_dst_conflict_o),
      .o_age_ctr      (),
      .o_alloc_index  (),
      .obs_index      ('0),
      .obs_valid      (),
      .obs_age        (),
      .obs_ready      (),
      .obs_granted    (),
      .obs_src1_tag   (),
      .obs_src1_gen   (),
      .obs_src2_tag   (),
      .obs_src2_gen   (),
      .obs_src3_tag   (),
      .obs_src3_gen   (),
      .obs_uop        (),
      .obs_meta       (),
      .obs_imm        (),
      .obs_dst_tag    (),
      .obs_dst_gen    (),
      .obs_src1_ready (),
      .obs_src2_ready (),
      .obs_src1_val   (),
      .obs_src2_val   (),
      .obs_src3_ready (),
      .obs_src3_val   (),
      .o_ins_total    (iq_ins_total_o),
      .o_grant_total  (iq_grant_total_o),
      .o_kill_total   (iq_kill_total_o),
      .o_wu_total     (),
      .o_wu_matched   (iq_wu_matched_o),
      .o_wu_dup       (iq_wu_dup_o),
      .o_wu_stale     (iq_wu_stale_o),
      .o_wu_miss      (iq_wu_miss_o),
      .o_wu2_matched  ()
  );

  assign iq_grant_valid_o   = iq_grant_valid[0];
  assign iq_grant_a_o       = iq_grant_a[0];
  assign iq_grant_b_o       = iq_grant_b[0];
  assign iq_grant_dst_tag_o = {{(32-TAG_W){1'b0}}, iq_grant_dst_tag[0]};
  assign iq_grant_dst_gen_o = {{(32-IGEN_W){1'b0}}, iq_grant_dst_gen[0]};
  assign iq_count_o         = {{(32-$clog2(IQ_DEPTH+1)){1'b0}}, iq_count};

  // ---------------------------------------------------------------------------
  // 6. Remote Execution Link (u_rlink)
  // ---------------------------------------------------------------------------
  localparam int unsigned RL_ID_W     = mosaic_uop_pkg::HART_W + IDX_W + RGEN_W + UOP_W;
  localparam int unsigned RL_DST_W    = TAG_W + PGEN_W;
  localparam int unsigned RL_OP_W     = $bits(mosaic_pkg::alu_op_e);
  localparam int unsigned RL_LID_W    = (IQ_DEPTH <= 1) ? 1 : $clog2(IQ_DEPTH);
  localparam int unsigned RL_REQ_BODY = RL_ID_W + RL_DST_W + RL_OP_W + 3 * XLEN;
  localparam int unsigned RL_REQ_W    = RL_REQ_BODY + RL_LID_W;
  localparam int unsigned RL_RSP_W    = RL_ID_W + RL_DST_W + XLEN + 1 + RL_LID_W;

  logic [RL_ID_W-1:0]     rl_req_id, rl_rem_rsp_id, rl_kill_id;
  logic [RL_DST_W-1:0]    rl_req_dst, rl_rem_rsp_dst;
  logic [RL_REQ_BODY-1:0] rl_req_payload;
  logic [RL_REQ_W-1:0]    rl_rem_req_payload;
  logic [RL_RSP_W-1:0]    rl_rem_rsp_payload, rl_rsp_payload;

  assign rl_req_id = {
    {mosaic_uop_pkg::HART_W{1'b0}},
    rlink_req_rob_index_i[IDX_W-1:0],
    rlink_req_rob_gen_i[RGEN_W-1:0],
    rlink_req_uop_index_i[UOP_W-1:0]
  };
  assign rl_req_dst = {
    rlink_req_dst_tag_i[TAG_W-1:0],
    rlink_req_dst_gen_i[PGEN_W-1:0]
  };
  assign rl_req_payload = {
    rlink_req_s2_i,
    rlink_req_s1_i,
    64'd0,
    RL_OP_W'(mosaic_pkg::ALU_ADD),
    rl_req_dst,
    rl_req_id
  };

  assign rl_rem_rsp_id = {
    {mosaic_uop_pkg::HART_W{1'b0}},
    rlink_rem_rsp_rob_index_i[IDX_W-1:0],
    rlink_rem_rsp_rob_gen_i[RGEN_W-1:0],
    rlink_rem_rsp_uop_index_i[UOP_W-1:0]
  };
  assign rl_rem_rsp_dst = {
    rlink_rem_rsp_dst_tag_i[TAG_W-1:0],
    rlink_rem_rsp_dst_gen_i[PGEN_W-1:0]
  };
  assign rl_rem_rsp_payload = {
    rlink_rem_rsp_lid_i[RL_LID_W-1:0],
    rlink_rem_rsp_fault_i,
    rlink_rem_rsp_val_i,
    rl_rem_rsp_dst,
    rl_rem_rsp_id
  };

  assign rl_kill_id = {
    {mosaic_uop_pkg::HART_W{1'b0}},
    rlink_kill_rob_index_i[IDX_W-1:0],
    rlink_kill_rob_gen_i[RGEN_W-1:0],
    rlink_kill_uop_index_i[UOP_W-1:0]
  };

  mosaic_remote_link u_rlink (
      .clk               (clk),
      .rst               (rst),
      .req_valid         (rlink_req_valid_i),
      .req_ready         (rlink_req_ready_o),
      .req_payload       (rl_req_payload),
      .rem_req_valid     (rlink_rem_req_valid_o),
      .rem_req_ready     (rlink_rem_req_ready_i),
      .rem_req_payload   (rl_rem_req_payload),
      .rem_rsp_valid     (rlink_rem_rsp_valid_i),
      .rem_rsp_ready     (rlink_rem_rsp_ready_o),
      .rem_rsp_payload   (rl_rem_rsp_payload),
      .rsp_valid         (rlink_rsp_valid_o),
      .rsp_ready         (rlink_rsp_ready_i),
      .rsp_payload       (rl_rsp_payload),
      .kill_valid        (rlink_kill_valid_i),
      .kill_ident        (rl_kill_id),
      .flush_valid       (rlink_flush_valid_i),
      .o_issued_ctr      (rlink_issued_ctr_o),
      .o_returned_ctr    (rlink_returned_ctr_o),
      .o_matched_ctr     (rlink_matched_ctr_o),
      .o_killed_ctr      (rlink_killed_ctr_o),
      .o_outstanding     (rlink_outstanding_o),
      .o_stale_rsp_ctr   (rlink_stale_rsp_ctr_o),
      .o_alias_rsp_ctr   (rlink_alias_rsp_ctr_o),
      .o_delivered_ctr   (rlink_delivered_ctr_o),
      .o_kill_missed_ctr (),
      .o_flush_ctr       (),
      .o_req_stall_ctr   (),
      .o_rsp_stall_ctr   (),
      .o_entry_valid     (),
      .o_entry_id        (),
      .o_entry_dst       (),
      .o_req_pipe_valid  (),
      .o_req_pipe        (),
      .o_rsp_pipe_valid  (),
      .o_rsp_pipe        (),
      .o_entries         (),
      .o_latency         (),
      .o_pipe_depth      (),
      .o_id_w            (),
      .o_dst_w           (),
      .o_op_w            (),
      .o_word_w          (),
      .o_link_id_w       (),
      .o_req_body_w      (),
      .o_req_w           (),
      .o_rsp_w           (),
      .o_cnt_w           (),
      .o_req_id_lo       (),
      .o_req_dst_lo      (),
      .o_req_op_lo       (),
      .o_req_imm_lo      (),
      .o_req_s1_lo       (),
      .o_req_s2_lo       (),
      .o_req_lid_lo      (),
      .o_rsp_id_lo       (),
      .o_rsp_dst_lo      (),
      .o_rsp_val_lo      (),
      .o_rsp_flt_lo      (),
      .o_rsp_lid_lo      ()
  );

  logic [RL_ID_W-1:0]  rl_rem_req_id_out, rl_rsp_id_out;
  logic [RL_DST_W-1:0] rl_rem_req_dst_out, rl_rsp_dst_out;
  assign rl_rem_req_id_out  = rl_rem_req_payload[0 +: RL_ID_W];
  assign rl_rem_req_dst_out = rl_rem_req_payload[RL_ID_W +: RL_DST_W];
  assign rlink_rem_req_lid_o       = {{(32-RL_LID_W){1'b0}}, rl_rem_req_payload[RL_REQ_BODY +: RL_LID_W]};
  assign rlink_rem_req_uop_index_o = {{(32-UOP_W){1'b0}}, rl_rem_req_id_out[0 +: UOP_W]};
  assign rlink_rem_req_rob_gen_o   = {{(32-RGEN_W){1'b0}}, rl_rem_req_id_out[UOP_W +: RGEN_W]};
  assign rlink_rem_req_rob_index_o = {{(32-IDX_W){1'b0}}, rl_rem_req_id_out[(UOP_W+RGEN_W) +: IDX_W]};
  assign rlink_rem_req_dst_gen_o   = {{(32-PGEN_W){1'b0}}, rl_rem_req_dst_out[0 +: PGEN_W]};
  assign rlink_rem_req_dst_tag_o   = {{(32-TAG_W){1'b0}}, rl_rem_req_dst_out[PGEN_W +: TAG_W]};

  assign rl_rsp_id_out  = rl_rsp_payload[0 +: RL_ID_W];
  assign rl_rsp_dst_out = rl_rsp_payload[RL_ID_W +: RL_DST_W];
  assign rlink_rsp_uop_index_o = {{(32-UOP_W){1'b0}}, rl_rsp_id_out[0 +: UOP_W]};
  assign rlink_rsp_rob_gen_o   = {{(32-RGEN_W){1'b0}}, rl_rsp_id_out[UOP_W +: RGEN_W]};
  assign rlink_rsp_rob_index_o = {{(32-IDX_W){1'b0}}, rl_rsp_id_out[(UOP_W+RGEN_W) +: IDX_W]};
  assign rlink_rsp_dst_gen_o   = {{(32-PGEN_W){1'b0}}, rl_rsp_dst_out[0 +: PGEN_W]};
  assign rlink_rsp_dst_tag_o   = {{(32-TAG_W){1'b0}}, rl_rsp_dst_out[PGEN_W +: TAG_W]};
  assign rlink_rsp_val_o       = rl_rsp_payload[(RL_ID_W+RL_DST_W) +: XLEN];

  // ---------------------------------------------------------------------------
  // 7. Resource-Ownership Reconfiguration FSM (u_owner)
  // ---------------------------------------------------------------------------
  localparam int unsigned OWN_GEN_W = $clog2(ROB_ENTRIES) + 1;
  localparam int unsigned OWN_CNT_W = $clog2(ROB_ENTRIES * MAX_UOPS + 1);

  logic [2:0]           own_state;
  logic [OWN_GEN_W-1:0] own_gen, own_old_gen, own_new_gen;
  logic [OWN_CNT_W-1:0] own_cnt_uop, own_cnt_res, own_cnt_crd, own_drain_cycles;

  mosaic_owner_fsm u_owner (
      .clk                      (clk),
      .rst                      (rst),
      .ctrl_valid               (owner_ctrl_valid_i),
      .ctrl_seq                 (owner_ctrl_seq_i[7:0]),
      .ctrl_ready               (owner_ctrl_ready_o),
      .ctrl_ok                  (owner_ctrl_ok_o),
      .ctrl_dup                 (owner_ctrl_dup_o),
      .ctrl_reject              (owner_ctrl_reject_o),
      .ack_valid                (owner_ack_valid_i),
      .ack_req                  (owner_ack_req_o),
      .ack_ok                   (owner_ack_ok_o),
      .ack_unexpected           (owner_ack_unexpected_o),
      .uop_new                  (owner_uop_new_i),
      .uop_done                 (owner_uop_done_i),
      .res_new                  (owner_res_new_i),
      .res_done                 (owner_res_done_i),
      .crd_new                  (owner_crd_new_i),
      .crd_done                 (owner_crd_done_i),
      .o_state                  (own_state),
      .o_stop_admit             (owner_stop_admit_o),
      .o_busy                   (owner_busy_o),
      .o_publish                (owner_publish_o),
      .o_owner_gen              (own_gen),
      .o_old_gen                (own_old_gen),
      .o_new_gen                (own_new_gen),
      .o_cnt_uop                (own_cnt_uop),
      .o_cnt_res                (own_cnt_res),
      .o_cnt_crd                (own_cnt_crd),
      .o_drain_cycles           (own_drain_cycles),
      .o_drain_stall            (owner_drain_stall_o),
      .o_ctrl_ok_count          (owner_ctrl_ok_count_o),
      .o_ctrl_dup_count         (owner_ctrl_dup_count_o),
      .o_ctrl_reject_count      (owner_ctrl_reject_count_o),
      .o_ack_ok_count           (owner_ack_ok_count_o),
      .o_ack_unexpected_count   (owner_ack_unexpected_count_o),
      .o_admit_after_stop_count (owner_admit_after_stop_count_o),
      .o_settle_unmatched_count (owner_settle_unmatched_count_o),
      .o_publish_count          (owner_publish_count_o),
      .o_abort_count            (owner_abort_count_o),
      .o_gen_w                  (),
      .o_cnt_w                  (),
      .o_seq_w                  (),
      .o_drain_limit            (owner_drain_limit_o),
      .o_states                 ()
  );

  assign owner_state_o        = {29'd0, own_state};
  assign owner_gen_o          = {{(32-OWN_GEN_W){1'b0}}, own_gen};
  assign owner_old_gen_o      = {{(32-OWN_GEN_W){1'b0}}, own_old_gen};
  assign owner_new_gen_o      = {{(32-OWN_GEN_W){1'b0}}, own_new_gen};
  assign owner_cnt_uop_o      = {{(32-OWN_CNT_W){1'b0}}, own_cnt_uop};
  assign owner_cnt_res_o      = {{(32-OWN_CNT_W){1'b0}}, own_cnt_res};
  assign owner_cnt_crd_o      = {{(32-OWN_CNT_W){1'b0}}, own_cnt_crd};
  assign owner_drain_cycles_o = {{(32-OWN_CNT_W){1'b0}}, own_drain_cycles};

  // ---------------------------------------------------------------------------
  // 8. Atomic Multi-Resource Lease Allocator (u_lease)
  // ---------------------------------------------------------------------------
  localparam int unsigned LS_REQ_COUNT = mosaic_cfg_pkg::MOSAIC_CLUSTERS
                                       + mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS;
  localparam int unsigned LS_POOLS     = 4;
  localparam int unsigned LS_SIZE_WB   = mosaic_cfg_pkg::MOSAIC_CLUSTERS
                                       * mosaic_cfg_pkg::MOSAIC_RESULT_FIFO;
  localparam int unsigned LS_LEASES    = LS_SIZE_WB;
  localparam int unsigned LS_GEN_W     = $clog2(ROB_ENTRIES) + 1;
  localparam int unsigned LS_ROW_W     = $clog2(LS_LEASES);
  localparam int unsigned LS_IDX_W     = LS_ROW_W + 1;
  localparam int unsigned LS_LEASE_W   = LS_IDX_W + LS_GEN_W;
  localparam int unsigned LS_SLOT_W    = $clog2(LS_SIZE_WB);

  logic [LS_REQ_COUNT-1:0]                ls_req_ready;
  logic [LS_REQ_COUNT*LS_LEASE_W-1:0]     ls_grant_id;
  logic [LS_REQ_COUNT*LS_POOLS*LS_SLOT_W-1:0] ls_grant_slot_unused;
  logic [LS_POOLS*LS_SIZE_WB-1:0]         ls_occ;
  logic [LS_LEASES-1:0]                   ls_live_mask;

  mosaic_lease_alloc u_lease (
      .clk                      (clk),
      .rst                      (rst),
      .req_valid                (lease_req_valid_i[LS_REQ_COUNT-1:0]),
      .req_mask                 (lease_req_mask_i[LS_REQ_COUNT*LS_POOLS-1:0]),
      .req_ready                (ls_req_ready),
      .grant_id                 (ls_grant_id),
      .grant_slot               (ls_grant_slot_unused),
      .rel_valid                (lease_rel_valid_i),
      .rel_id                   (lease_rel_id_i[LS_LEASE_W-1:0]),
      .rel_ok                   (lease_rel_ok_o),
      .rel_stale                (lease_rel_stale_o),
      .rel_repeat               (lease_rel_repeat_o),
      .rel_after_cancel         (lease_rel_after_cancel_o),
      .can_valid                (lease_can_valid_i),
      .can_id                   (lease_can_id_i[LS_LEASE_W-1:0]),
      .can_ok                   (lease_can_ok_o),
      .can_stale                (lease_can_stale_o),
      .can_repeat               (lease_can_repeat_o),
      .can_after_release        (lease_can_after_release_o),
      .o_occ                    (ls_occ),
      .o_occ_count_alu          (),
      .o_occ_count_md           (),
      .o_occ_count_wb           (),
      .o_occ_count_net          (),
      .o_lease_live             (ls_live_mask),
      .o_lease_used             (),
      .o_lease_end_kind         (),
      .o_lease_gen              (),
      .o_lease_mask             (),
      .o_lease_slot             (),
      .o_rr                     (),
      .o_grant_count            (lease_grant_count_o),
      .o_rel_ok_count           (lease_rel_ok_count_o),
      .o_can_ok_count           (lease_can_ok_count_o),
      .o_rel_stale_count        (lease_rel_stale_count_o),
      .o_can_stale_count        (lease_can_stale_count_o),
      .o_rel_repeat_count       (),
      .o_can_repeat_count       (),
      .o_rel_after_cancel_count (),
      .o_can_after_release_count(),
      .o_live_count             (lease_live_count_o),
      .o_req_count              (),
      .o_pools                  (),
      .o_leases                 (),
      .o_max_sz                 (),
      .o_gen_w                  (),
      .o_slot_w                 (),
      .o_lease_w                (),
      .o_size_alu               (),
      .o_size_md                (),
      .o_size_wb                (),
      .o_size_net               ()
  );

  assign lease_req_ready_o = {{(32-LS_REQ_COUNT){1'b0}}, ls_req_ready};
  assign lease_grant_id0_o = {{(32-LS_LEASE_W){1'b0}}, ls_grant_id[0*LS_LEASE_W +: LS_LEASE_W]};
  assign lease_grant_id1_o = {{(32-LS_LEASE_W){1'b0}}, ls_grant_id[1*LS_LEASE_W +: LS_LEASE_W]};
  assign lease_grant_id2_o = {{(32-LS_LEASE_W){1'b0}}, ls_grant_id[2*LS_LEASE_W +: LS_LEASE_W]};
  assign lease_occ_o       = {{(32-LS_POOLS*LS_SIZE_WB){1'b0}}, ls_occ};
  assign lease_live_mask_o = {{(32-LS_LEASES){1'b0}}, ls_live_mask};

  // ---------------------------------------------------------------------------
  // 9. Dynamic Lane Borrowing Broker (u_lane)
  // ---------------------------------------------------------------------------
  mosaic_lane_broker u_lane (
      .clk                 (clk),
      .rst                 (rst),
      .req_valid_i         (lane_req_valid_i),
      .req_quota_i         (lane_req_quota_i),
      .macro_live_i        (lane_macro_live_i),
      .macro_new_i         (lane_macro_new_i),
      .macro_done_i        (lane_macro_done_i),
      .elem_new_i          (lane_elem_new_i),
      .elem_done_i         (lane_elem_done_i),
      .wb_new_i            (lane_wb_new_i),
      .wb_done_i           (lane_wb_done_i),
      .ack_i               (lane_ack_i),
      .o_quota             (lane_quota_o),
      .o_req_quota         (lane_req_quota_o),
      .o_stop_admit        (lane_stop_admit_o),
      .o_busy              (lane_busy_o),
      .o_gen               (lane_gen_o),
      .o_publish_ctr       (lane_publish_ctr_o),
      .o_ack_req_ctr       (lane_ack_req_ctr_o),
      .o_ack_ctr           (lane_ack_ctr_o),
      .o_req_mid_macro_ctr (lane_req_mid_macro_ctr_o),
      .o_pub_mid_macro_ctr (lane_pub_mid_macro_ctr_o),
      .o_abort_ctr         (lane_abort_ctr_o),
      .o_quota_max         (),
      .o_quota_reset       ()
  );

  // ---------------------------------------------------------------------------
  // 10. Credit-Bounded Result FIFO (u_rfifo)
  // ---------------------------------------------------------------------------
  localparam int unsigned RF_ENTRIES   = mosaic_cfg_pkg::MOSAIC_RESULT_FIFO;
  localparam int unsigned RF_PRODUCERS = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER
                                       + mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS
                                       + mosaic_cfg_pkg::MOSAIC_LSU_UNITS;
  localparam int unsigned RF_CNT_W     = $clog2(RF_ENTRIES + 1);
  localparam int unsigned RF_OFF_DATA  = 2 * XLEN + 1;
  localparam int unsigned RF_OFF_UOP   = RF_OFF_DATA + XLEN;
  localparam int unsigned RF_OFF_GEN   = RF_OFF_UOP + UOP_W;
  localparam int unsigned RF_OFF_INDEX = RF_OFF_GEN + RGEN_W;
  localparam int unsigned RF_ENTRY_W   = RF_OFF_INDEX + IDX_W;

  logic [RF_PRODUCERS-1:0]         rf_p_valid, rf_p_ready;
  logic [RF_PRODUCERS*RF_ENTRY_W-1:0] rf_p_pay;
  logic [RF_ENTRY_W-1:0]           rf_p0_pay, rf_c_pay;
  logic [RF_CNT_W-1:0]             rf_count;

  assign rf_p0_pay = {
    rfifo_p0_rob_index_i[IDX_W-1:0],
    rfifo_p0_rob_gen_i[RGEN_W-1:0],
    rfifo_p0_uop_index_i[UOP_W-1:0],
    rfifo_p0_data_i,
    rfifo_p0_exc_i,
    64'd0,
    64'd0
  };
  assign rf_p_valid = {{(RF_PRODUCERS-1){1'b0}}, rfifo_p0_valid_i};
  assign rf_p_pay   = {{((RF_PRODUCERS-1)*RF_ENTRY_W){1'b0}}, rf_p0_pay};
  assign rfifo_p0_ready_o = rf_p_ready[0];

  mosaic_result_fifo u_rfifo (
      .clk              (clk),
      .rst              (rst),
      .p_valid          (rf_p_valid),
      .p_ready          (rf_p_ready),
      .p_pay            (rf_p_pay),
      .c_valid          (rfifo_c_valid_o),
      .c_ready          (rfifo_c_ready_i),
      .c_pay            (rf_c_pay),
      .kill_valid       (rfifo_kill_valid_i),
      .kill_all         (rfifo_kill_all_i),
      .kill_rob_index   (rfifo_kill_rob_index_i[IDX_W-1:0]),
      .kill_rob_gen     (rfifo_kill_rob_gen_i[RGEN_W-1:0]),
      .o_count          (rf_count),
      .o_occ            (),
      .o_exc_occ        (),
      .o_push_ctr       (rfifo_push_ctr_o),
      .o_pop_ctr        (rfifo_pop_ctr_o),
      .o_kill_ctr       (rfifo_kill_ctr_o),
      .o_kill_offer_ctr (rfifo_kill_offer_ctr_o),
      .o_kill_total     (rfifo_kill_total_o),
      .o_entry_pay      ()
  );

  assign rfifo_c_exc_o       = rf_c_pay[2*XLEN];
  assign rfifo_c_data_o      = rf_c_pay[RF_OFF_DATA +: XLEN];
  assign rfifo_c_uop_index_o = {{(32-UOP_W){1'b0}}, rf_c_pay[RF_OFF_UOP +: UOP_W]};
  assign rfifo_c_rob_gen_o   = {{(32-RGEN_W){1'b0}}, rf_c_pay[RF_OFF_GEN +: RGEN_W]};
  assign rfifo_c_rob_index_o = {{(32-IDX_W){1'b0}}, rf_c_pay[RF_OFF_INDEX +: IDX_W]};
  assign rfifo_count_o       = {{(32-RF_CNT_W){1'b0}}, rf_count};

endmodule : mosaic_fabric_transition_tb

`resetall
`default_nettype wire
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
