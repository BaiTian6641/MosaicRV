// ============================================================================
// mosaic_stage12_invariants_tb.sv -- Composite RTL testbench for Stage G1
// scalar & execution-fabric verification work packages:
//   - V-026 (CASE=muldiv.long_latency_and_reuse)
//   - V-027 (CASE=rename.prf_unique_producer)
//   - V-032 (CASE=fabric.credit_conservation_backpressure)
//   - V-033 (CASE=fabric.bounded_forward_progress)
//
// Instantiates the real shipping RTL modules without stubs or behavioral mocks:
//   1. mosaic_md_unit       (u_md)
//   2. mosaic_wb_arbiter    (u_wb)
//   3. mosaic_prf           (u_prf)
//   4. mosaic_recovery      (u_recovery)
//   5. mosaic_rob           (u_rob)
//   6. mosaic_rename        (u_ren1: 1-wide, u_ren2: 2-wide)
//   7. mosaic_result_fifo   (u_rfifo: all 3 producer ports into 2-entry buffer)
//   8. mosaic_remote_link   (u_rlink)
//   9. mosaic_iq            (u_iq)
//  10. mosaic_lease_alloc   (u_lease)
//  11. mosaic_owner_fsm     (u_owner)
//  12. mosaic_arbiter       (u_arb)
// ============================================================================

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off PINCONNECTEMPTY */
/* verilator lint_off MODDUP */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

`default_nettype none
`resetall

module mosaic_stage12_invariants_tb (
    input  logic        clk,
    input  logic        rst,

    // -------------------------------------------------------------------------
    // 1. M-Extension Unit (mosaic_md_unit: u_md) + optional direct route to WB
    // -------------------------------------------------------------------------
    input  logic        md_req_valid_i,
    output logic        md_req_ready_o,
    input  logic [2:0]  md_req_op_i,
    input  logic        md_req_w_i,
    input  logic [63:0] md_req_a_i,
    input  logic [63:0] md_req_b_i,
    input  logic [31:0] md_req_rob_index_i,
    input  logic [31:0] md_req_rob_gen_i,
    input  logic [31:0] md_req_uop_index_i,
    input  logic [31:0] md_req_dst_tag_i,
    input  logic [31:0] md_req_dst_gen_i,
    input  logic        md_flush_i,
    input  logic        md_connect_wb_i,   // when 1, u_md drives u_wb source 0
    input  logic        md_wb_ready_i,     // used when md_connect_wb_i == 0
    output logic        md_wb_valid_o,
    output logic [31:0] md_wb_rob_index_o,
    output logic [31:0] md_wb_rob_gen_o,
    output logic [31:0] md_wb_uop_index_o,
    output logic [31:0] md_wb_dst_tag_o,
    output logic [31:0] md_wb_dst_gen_o,
    output logic        md_wb_dst_x0_o,
    output logic        md_wb_value_valid_o,
    output logic [63:0] md_wb_value_o,
    output logic        md_busy_o,
    output logic [31:0] md_accepted_ctr_o,
    output logic [31:0] md_completed_ctr_o,
    output logic [31:0] md_cancelled_ctr_o,
    output logic [31:0] md_killed_res_ctr_o,

    // -------------------------------------------------------------------------
    // 2. Writeback Arbiter (mosaic_wb_arbiter: u_wb, 4 sources)
    // -------------------------------------------------------------------------
    input  logic        wb_valid_i       [0:3],
    output logic        wb_ready_o       [0:3],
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
    output logic [31:0] wb_wr_ctr_o,
    output logic [31:0] wb_wake_ctr_o,
    output logic [31:0] wb_stale_ctr_o,
    output logic [31:0] wb_dup_ctr_o,
    output logic [31:0] wb_rob_stale_ctr_o,
    output logic [31:0] wb_rob_dup_ctr_o,
    output logic [31:0] wb_rob_ok_ctr_o,
    output logic [31:0] wb_collision_ctr_o,
    output logic [31:0] wb_drop_ctr_o,
    input  logic [2:0]  wb_q_valid_i,
    input  logic [31:0] wb_q_tag0_i,
    input  logic [31:0] wb_q_tag1_i,
    input  logic [31:0] wb_q_tag2_i,
    input  logic [31:0] wb_q_gen0_i,
    input  logic [31:0] wb_q_gen1_i,
    input  logic [31:0] wb_q_gen2_i,
    output logic [2:0]  wb_q_written_o,

    // -------------------------------------------------------------------------
    // 3. Physical Register File (mosaic_prf: u_prf, 4 banks)
    // -------------------------------------------------------------------------
    input  logic [3:0]  prf_rd_valid_i,
    output logic [3:0]  prf_rd_ready_o,
    input  logic [31:0] prf_rd_tag0_i,
    input  logic [31:0] prf_rd_tag1_i,
    input  logic [31:0] prf_rd_tag2_i,
    input  logic [31:0] prf_rd_tag3_i,
    input  logic [31:0] prf_rd_gen0_i,
    input  logic [31:0] prf_rd_gen1_i,
    input  logic [31:0] prf_rd_gen2_i,
    input  logic [31:0] prf_rd_gen3_i,
    output logic [3:0]  prf_rsp_valid_o,
    output logic [63:0] prf_rsp_data0_o,
    output logic [63:0] prf_rsp_data1_o,
    output logic [63:0] prf_rsp_data2_o,
    output logic [63:0] prf_rsp_data3_o,
    output logic [3:0]  prf_rsp_gen_mismatch_o,
    output logic [3:0]  prf_rsp_never_written_o,
    output logic [31:0] prf_wr_ctr_o,
    output logic [31:0] prf_rd_ctr_o,
    output logic [31:0] prf_conflict_ctr_o,
    output logic [31:0] prf_mismatch_ctr_o,
    output logic [31:0] prf_invalid_ctr_o,
    output logic        prf_busy_o,

    // -------------------------------------------------------------------------
    // 4. Recovery & Rename (mosaic_recovery: u_recovery)
    // -------------------------------------------------------------------------
    input  logic        rec_alloc_valid_i,
    input  logic [31:0] rec_alloc_rd_i,
    input  logic [31:0] rec_alloc_rob_gen_i,
    input  logic        rec_ckpt_valid_i,
    input  logic [31:0] rec_ckpt_rob_gen_i,
    input  logic        rec_commit_valid_i,
    input  logic [31:0] rec_commit_rd_i,
    input  logic [31:0] rec_commit_tag_i,
    input  logic [31:0] rec_commit_gen_i,
    input  logic        rec_rob_retire_i,
    input  logic        rec_free_valid_i,
    input  logic [31:0] rec_free_tag_i,
    input  logic [31:0] rec_free_gen_i,
    input  logic        rec_redirect0_valid_i,
    input  logic [31:0] rec_redirect0_rob_gen_i,
    input  logic [63:0] rec_redirect0_pc_i,
    input  logic        rec_redirect0_is_fault_i,
    output logic        rec_alloc_accepted_o,
    output logic [31:0] rec_alloc_new_tag_o,
    output logic [31:0] rec_alloc_new_gen_o,
    output logic [31:0] rec_alloc_old_tag_o,
    output logic [31:0] rec_alloc_old_gen_o,
    output logic        rec_wb_accepted_o,
    output logic        rec_wb_stale_o,
    output logic        rec_free_accepted_o,
    output logic        rec_free_stale_o,
    output logic        rec_free_double_o,
    output logic        rec_squash_o,
    output logic [31:0] rec_free_count_o,

    // -------------------------------------------------------------------------
    // 5. Reorder Buffer (mosaic_rob: u_rob)
    // -------------------------------------------------------------------------
    input  logic        rob_alloc_valid0_i,
    input  logic [31:0] rob_alloc_tag0_i,
    input  logic [63:0] rob_alloc_pc0_i,
    input  logic [31:0] rob_alloc_num_uops0_i,
    input  logic        rob_alloc_exc0_i,
    input  logic        rob_alloc_open0_i,
    output logic        rob_alloc_ok0_o,
    output logic [31:0] rob_alloc_index0_o,
    output logic [31:0] rob_alloc_gen0_o,
    input  logic        rob_retire_req0_i,
    output logic        rob_retire_ack0_o,
    output logic        rob_head_valid0_o,
    output logic        rob_head_ready0_o,
    output logic        rob_head_complete0_o,
    output logic [31:0] rob_head_index0_o,
    output logic [31:0] rob_head_gen0_o,
    output logic [31:0] rob_head_tag0_o,
    input  logic        rob_flush_valid_i,
    output logic [31:0] rob_occupied_o,
    output logic [31:0] rob_alloc_total_o,
    output logic [31:0] rob_retired_total_o,
    output logic [31:0] rob_squashed_total_o,
    output logic [31:0] rob_gen_counter_o,

    // -------------------------------------------------------------------------
    // 6. Rename Width Configurations (u_ren1: 1-wide, u_ren2: 2-wide) for V-027
    // -------------------------------------------------------------------------
    input  logic        ren_use_for_wb_i, // when 1, u_wb queries u_ren2 instead of u_recovery
    input  logic        ren1_alloc_req_i,
    input  logic [4:0]  ren1_alloc_rd_i,
    output logic        ren1_alloc_accepted_o,
    output logic        ren1_alloc_exhausted_o,
    output logic        ren1_alloc_new_valid_o,
    output logic [31:0] ren1_alloc_new_tag_o,
    output logic [31:0] ren1_alloc_new_gen_o,
    output logic        ren1_alloc_old_valid_o,
    output logic [31:0] ren1_alloc_old_tag_o,
    output logic [31:0] ren1_alloc_old_gen_o,
    input  logic [4:0]  ren1_rs0_addr_i,
    input  logic [4:0]  ren1_rs1_addr_i,
    output logic        ren1_rs0_ready_o,
    output logic        ren1_rs1_ready_o,
    output logic [31:0] ren1_rs0_tag_o,
    output logic [31:0] ren1_rs0_gen_o,
    output logic [31:0] ren1_rs1_tag_o,
    output logic [31:0] ren1_rs1_gen_o,
    input  logic        ren1_wb_valid_i,
    input  logic [31:0] ren1_wb_tag_i,
    input  logic [31:0] ren1_wb_gen_i,
    output logic        ren1_wb_accepted_o,
    output logic        ren1_wb_stale_o,
    output logic        ren1_wb_duplicate_o,
    input  logic        ren1_free_valid_i,
    input  logic [31:0] ren1_free_tag_i,
    input  logic [31:0] ren1_free_gen_i,
    output logic        ren1_free_accepted_o,
    output logic        ren1_free_stale_o,
    output logic        ren1_free_double_o,
    input  logic        ren1_commit_valid_i,
    input  logic [4:0]  ren1_commit_rd_i,
    input  logic [31:0] ren1_commit_tag_i,
    input  logic [31:0] ren1_commit_gen_i,
    output logic        ren1_commit_accepted_o,
    input  logic        ren1_ckpt_valid_i,
    input  logic        ren1_squash_i,
    input  logic        ren1_flush_restore_i,
    output logic [31:0] ren1_free_count_o,
    output logic [31:0] ren1_journal_free_count_o,

    // 2-wide rename (u_ren2)
    input  logic        ren2_alloc_req0_i,
    input  logic        ren2_alloc_req1_i,
    input  logic [4:0]  ren2_alloc_rd0_i,
    input  logic [4:0]  ren2_alloc_rd1_i,
    input  logic        ren2_alloc_bias_en_i,
    input  logic [31:0] ren2_alloc_bias_bank0_i,
    input  logic [31:0] ren2_alloc_bias_bank1_i,
    output logic        ren2_alloc_accepted0_o,
    output logic        ren2_alloc_accepted1_o,
    output logic        ren2_alloc_exhausted0_o,
    output logic        ren2_alloc_exhausted1_o,
    output logic        ren2_alloc_new_valid0_o,
    output logic        ren2_alloc_new_valid1_o,
    output logic [31:0] ren2_alloc_new_tag0_o,
    output logic [31:0] ren2_alloc_new_tag1_o,
    output logic [31:0] ren2_alloc_new_gen0_o,
    output logic [31:0] ren2_alloc_new_gen1_o,
    output logic        ren2_alloc_old_valid0_o,
    output logic        ren2_alloc_old_valid1_o,
    output logic [31:0] ren2_alloc_old_tag0_o,
    output logic [31:0] ren2_alloc_old_tag1_o,
    output logic [31:0] ren2_alloc_old_gen0_o,
    output logic [31:0] ren2_alloc_old_gen1_o,
    input  logic [4:0]  ren2_rs0_addr_i,
    input  logic [4:0]  ren2_rs1_addr_i,
    input  logic [4:0]  ren2_rs3_addr_i,
    input  logic [4:0]  ren2_rs4_addr_i,
    output logic        ren2_rs0_ready_o,
    output logic        ren2_rs1_ready_o,
    output logic        ren2_rs3_ready_o,
    output logic        ren2_rs4_ready_o,
    output logic        ren2_rs3_bypass_o,
    output logic        ren2_rs4_bypass_o,
    output logic [31:0] ren2_rs0_tag_o,
    output logic [31:0] ren2_rs0_gen_o,
    output logic [31:0] ren2_rs1_tag_o,
    output logic [31:0] ren2_rs1_gen_o,
    output logic [31:0] ren2_rs3_tag_o,
    output logic [31:0] ren2_rs3_gen_o,
    output logic [31:0] ren2_rs4_tag_o,
    output logic [31:0] ren2_rs4_gen_o,
    input  logic        ren2_wb_valid_i,
    input  logic [31:0] ren2_wb_tag_i,
    input  logic [31:0] ren2_wb_gen_i,
    output logic        ren2_wb_accepted_o,
    output logic        ren2_wb_stale_o,
    output logic        ren2_wb_duplicate_o,
    input  logic        ren2_free_valid_i,
    input  logic [31:0] ren2_free_tag_i,
    input  logic [31:0] ren2_free_gen_i,
    output logic        ren2_free_accepted_o,
    output logic        ren2_free_stale_o,
    output logic        ren2_free_double_o,
    input  logic        ren2_commit_valid0_i,
    input  logic        ren2_commit_valid1_i,
    input  logic [4:0]  ren2_commit_rd0_i,
    input  logic [4:0]  ren2_commit_rd1_i,
    input  logic [31:0] ren2_commit_tag0_i,
    input  logic [31:0] ren2_commit_tag1_i,
    input  logic [31:0] ren2_commit_gen0_i,
    input  logic [31:0] ren2_commit_gen1_i,
    output logic        ren2_commit_accepted0_o,
    output logic        ren2_commit_accepted1_o,
    input  logic        ren2_ckpt_valid_i,
    input  logic        ren2_squash_i,
    input  logic        ren2_flush_restore_i,
    output logic [31:0] ren2_free_count_o,
    output logic [31:0] ren2_journal_free_count_o,

    // -------------------------------------------------------------------------
    // 7. Result FIFO (mosaic_result_fifo: u_rfifo, 3 producers into 2 slots)
    // -------------------------------------------------------------------------
    input  logic [2:0]  rfifo_p_valid_i,
    output logic [2:0]  rfifo_p_ready_o,
    input  logic [31:0] rfifo_p_rob_index_i [0:2],
    input  logic [31:0] rfifo_p_rob_gen_i   [0:2],
    input  logic [31:0] rfifo_p_uop_index_i [0:2],
    input  logic [63:0] rfifo_p_data_i      [0:2],
    input  logic        rfifo_p_exc_i       [0:2],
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
    output logic [31:0] rfifo_kill_total_o,
    output logic [31:0] rfifo_entries_param_o,

    // -------------------------------------------------------------------------
    // 8. Remote Link (mosaic_remote_link: u_rlink)
    // -------------------------------------------------------------------------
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

    // -------------------------------------------------------------------------
    // 9. Issue Queue (mosaic_iq: u_iq)
    // -------------------------------------------------------------------------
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
    input  logic        iq_wu_override_i,
    input  logic        iq_wu_valid_i,
    input  logic [31:0] iq_wu_tag_i,
    input  logic [31:0] iq_wu_gen_i,
    input  logic [63:0] iq_wu_val_i,
    input  logic        iq_grant_enable_i,
    input  logic        iq_grant_ready_i,
    output logic        iq_grant_valid_o,
    output logic [63:0] iq_grant_a_o,
    output logic [63:0] iq_grant_b_o,
    output logic [31:0] iq_grant_rob_index_o,
    output logic [31:0] iq_grant_dst_tag_o,
    input  logic        iq_kill_valid_i,
    input  logic [31:0] iq_kill_rob_index_i,
    input  logic [31:0] iq_kill_rob_gen_i,
    input  logic        iq_kill_younger_i,
    output logic [31:0] iq_count_o,
    output logic        iq_full_o,
    output logic [31:0] iq_ins_total_o,
    output logic [31:0] iq_grant_total_o,
    output logic [31:0] iq_kill_total_o,
    output logic [31:0] iq_entries_param_o,

    // -------------------------------------------------------------------------
    // 10. Lease Allocator (mosaic_lease_alloc: u_lease)
    // -------------------------------------------------------------------------
    input  logic [31:0] lease_req_valid_i,
    input  logic [31:0] lease_req_mask_i,
    output logic [31:0] lease_req_ready_o,
    output logic [31:0] lease_grant_id0_o,
    output logic [31:0] lease_grant_id1_o,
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
    output logic [31:0] lease_live_count_o,
    output logic [31:0] lease_grant_count_o,
    output logic [31:0] lease_rel_ok_count_o,
    output logic [31:0] lease_can_ok_count_o,
    output logic [31:0] lease_slots_param_o,

    // -------------------------------------------------------------------------
    // 11. Owner FSM (mosaic_owner_fsm: u_owner)
    // -------------------------------------------------------------------------
    input  logic        owner_ctrl_valid_i,
    input  logic [7:0]  owner_ctrl_seq_i,
    output logic        owner_ctrl_ready_o,
    output logic        owner_ctrl_ok_o,
    input  logic        owner_ack_valid_i,
    output logic        owner_ack_req_o,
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
    output logic        owner_drain_stall_o,
    output logic [31:0] owner_abort_count_o,

    // -------------------------------------------------------------------------
    // 12. Quota-Bounded Service Arbiter (mosaic_arbiter: u_arb)
    // -------------------------------------------------------------------------
    input  logic [3:0]  arb_req_valid_i,
    input  logic [31:0] arb_req_src0_i,
    input  logic [31:0] arb_req_src1_i,
    input  logic [31:0] arb_req_src2_i,
    input  logic [31:0] arb_req_src3_i,
    output logic [3:0]  arb_req_ready_o,
    input  logic        arb_srv_busy_i,
    output logic        arb_srv_go_o,
    output logic [31:0] arb_srv_class_o,
    output logic [31:0] arb_srv_src_o,
    output logic [31:0] arb_window_index_o,
    output logic [31:0] arb_window_grants_o,
    output logic [31:0] arb_used0_o,
    output logic [31:0] arb_used1_o,
    output logic [31:0] arb_used2_o,
    output logic [31:0] arb_used3_o,
    output logic [31:0] arb_pend0_o,
    output logic [31:0] arb_pend1_o,
    output logic [31:0] arb_pend2_o,
    output logic [31:0] arb_pend3_o,
    output logic [31:0] arb_grant_ctr_o,
    output logic [31:0] arb_escape_ctr_o,
    output logic [31:0] arb_accept_ctr_o,
    output logic [31:0] arb_refuse_ctr_o,
    output logic [31:0] arb_stall_ctr_o,
    output logic [31:0] arb_drop_ctr_o,
    output logic [31:0] arb_busy_run_max_o,
    output logic        arb_assumption_violated_o,
    output logic [31:0] arb_window_param_o,
    output logic [31:0] arb_d_max_param_o,
    output logic [31:0] arb_depth_param_o,
    output logic [31:0] arb_quota0_param_o,
    output logic [31:0] arb_quota1_param_o,
    output logic [31:0] arb_quota2_param_o,
    output logic [31:0] arb_quota3_param_o
);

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
  localparam int unsigned BANK_W      = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
  localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO;
  localparam int unsigned ROB_CNT_W   = $clog2(MAX_UOPS + 1);
  localparam int unsigned ROB_OCC_W   = $clog2(ROB_ENTRIES + 1);
  localparam int unsigned S12_REC_ID_W    = 2 * IDX_W;
  localparam int unsigned S12_REC_EPOCH_W = IDX_W + 1;
  localparam int unsigned IQ_DEPTH    = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
  localparam int unsigned IQ_GRANTS   = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
  localparam int unsigned IQ_UOP_W    = IDX_W + RGEN_W + UOP_W;

  // ---------------------------------------------------------------------------
  // 1. M-Extension Unit (u_md)
  // ---------------------------------------------------------------------------
  mosaic_uop_pkg::wb_event_t md_wb_ev;
  logic md_wb_valid, md_wb_ready;
  logic [SOURCES-1:0] wb_prod_ready;

  assign md_wb_ready = md_connect_wb_i ? wb_prod_ready[0] : md_wb_ready_i;

  mosaic_md_unit #(.HART_ID(0)) u_md (
      .clk            (clk),
      .rst            (rst),
      .req_valid      (md_req_valid_i),
      .req_ready      (md_req_ready_o),
      .req_op         (mosaic_pkg::md_op_e'(md_req_op_i)),
      .req_w          (md_req_w_i),
      .req_a          (md_req_a_i),
      .req_b          (md_req_b_i),
      .req_rob_index  (md_req_rob_index_i[IDX_W-1:0]),
      .req_rob_gen    (md_req_rob_gen_i[RGEN_W-1:0]),
      .req_uop_index  (md_req_uop_index_i[UOP_W-1:0]),
      .req_dst_tag    (md_req_dst_tag_i[TAG_W-1:0]),
      .req_dst_gen    (md_req_dst_gen_i[IGEN_W-1:0]),
      .flush_i        (md_flush_i),
      .wb_ev          (md_wb_ev),
      .wb_valid       (md_wb_valid),
      .wb_ready       (md_wb_ready),
      .o_busy         (md_busy_o),
      .o_accepted_ctr (md_accepted_ctr_o),
      .o_completed_ctr(md_completed_ctr_o),
      .o_cancelled_ctr(md_cancelled_ctr_o),
      .o_killed_res_ctr(md_killed_res_ctr_o),
      .wb2_valid_o    (),
      .wb2_ev_o       ()
  );

  assign md_wb_valid_o       = md_wb_valid;
  assign md_wb_rob_index_o   = {{(32-IDX_W){1'b0}}, md_wb_ev.id.rob_index};
  assign md_wb_rob_gen_o     = {{(32-RGEN_W){1'b0}}, md_wb_ev.id.rob_gen};
  assign md_wb_uop_index_o   = {{(32-UOP_W){1'b0}}, md_wb_ev.id.uop_index};
  assign md_wb_dst_tag_o     = {{(32-TAG_W){1'b0}}, md_wb_ev.dst.tag};
  assign md_wb_dst_gen_o     = {{(32-PGEN_W){1'b0}}, md_wb_ev.dst.gen};
  assign md_wb_dst_x0_o      = md_wb_ev.dst.x0;
  assign md_wb_value_valid_o = md_wb_ev.value_valid;
  assign md_wb_value_o       = md_wb_ev.value;

  // ---------------------------------------------------------------------------
  // 2 & 3. Writeback Arbiter (u_wb) + PRF (u_prf)
  // ---------------------------------------------------------------------------
  mosaic_uop_pkg::wb_event_t wb_ev [0:SOURCES-1];
  logic [SOURCES-1:0] wb_prod_valid;

  for (genvar s = 0; s < SOURCES; s++) begin : g_wb_src
    if (s == 0) begin : g_s0
      assign wb_prod_valid[0] = md_connect_wb_i ? md_wb_valid : wb_valid_i[0];
      assign wb_ev[0].id.hart      = '0;
      assign wb_ev[0].id.rob_index = md_connect_wb_i ? md_wb_ev.id.rob_index : wb_rob_index_i[0][IDX_W-1:0];
      assign wb_ev[0].id.rob_gen   = md_connect_wb_i ? md_wb_ev.id.rob_gen   : wb_rob_gen_i[0][RGEN_W-1:0];
      assign wb_ev[0].id.uop_index = md_connect_wb_i ? md_wb_ev.id.uop_index : wb_uop_index_i[0][UOP_W-1:0];
      assign wb_ev[0].dst.tag      = md_connect_wb_i ? md_wb_ev.dst.tag      : wb_tag_i[0][TAG_W-1:0];
      assign wb_ev[0].dst.gen      = md_connect_wb_i ? md_wb_ev.dst.gen      : wb_gen_i[0][PGEN_W-1:0];
      assign wb_ev[0].dst.x0       = md_connect_wb_i ? md_wb_ev.dst.x0       : wb_x0_i[0];
      assign wb_ev[0].value_valid  = md_connect_wb_i ? md_wb_ev.value_valid  : wb_value_valid_i[0];
      assign wb_ev[0].value        = md_connect_wb_i ? md_wb_ev.value        : wb_value_i[0];
      assign wb_ev[0].exc.valid    = md_connect_wb_i ? md_wb_ev.exc.valid    : wb_exc_valid_i[0];
      assign wb_ev[0].exc.cause    = '0;
      assign wb_ev[0].exc.tval     = '0;
      assign wb_ev[0].is_store     = md_connect_wb_i ? md_wb_ev.is_store     : wb_is_store_i[0];
      assign wb_ev[0].is_load      = md_connect_wb_i ? md_wb_ev.is_load      : wb_is_load_i[0];
    end else begin : g_sn
      assign wb_prod_valid[s]      = wb_valid_i[s];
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
    assign wb_ready_o[s] = wb_prod_ready[s];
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
  logic                    ren2_wb_accepted, ren2_wb_stale, ren2_wb_duplicate;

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

  logic [IDX_W-1:0] stash_rd [0:RET_LANES-1];
  logic             stash_valid_unused [0:RET_LANES-1];
  logic [XLEN-1:0]  stash_value_unused [0:RET_LANES-1];
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_stash_tie
    assign stash_rd[lane] = '0;
  end

  logic [2:0]  wb_q_written_unused;
  logic [31:0] wb_pub_ctr_unused, wb_wide_gen_ctr_unused, wb_rob_bad_ctr_unused;
  logic [31:0] wb_store_ctr_unused, wb_load_ctr_unused;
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
      .ren_wb_accepted   (ren_use_for_wb_i ? ren2_wb_accepted  : rec_wb_accepted),
      .ren_wb_stale      (ren_use_for_wb_i ? ren2_wb_stale     : rec_wb_stale),
      .ren_wb_duplicate  (ren_use_for_wb_i ? ren2_wb_duplicate : rec_wb_duplicate),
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
      .q_tag             ({wb_q_tag2_i[TAG_W-1:0], wb_q_tag1_i[TAG_W-1:0], wb_q_tag0_i[TAG_W-1:0]}),
      .q_gen             ({wb_q_gen2_i[IGEN_W-1:0], wb_q_gen1_i[IGEN_W-1:0], wb_q_gen0_i[IGEN_W-1:0]}),
      .q_written         (wb_q_written_o),
      .stash_rd          (stash_rd),
      .stash_valid       (stash_valid_unused),
      .stash_value       (stash_value_unused),
      .o_wr_ctr          (wb_wr_ctr_o),
      .o_wake_ctr        (wb_wake_ctr_o),
      .o_stale_ctr       (wb_stale_ctr_o),
      .o_dup_ctr         (wb_dup_ctr_o),
      .o_rob_stale_ctr   (wb_rob_stale_ctr_o),
      .o_rob_dup_ctr     (wb_rob_dup_ctr_o),
      .o_rob_ok_ctr      (wb_rob_ok_ctr_o),
      .o_collision_ctr   (wb_collision_ctr_o),
      .o_drop_ctr        (wb_drop_ctr_o),
      .o_pub_ctr         (wb_pub_ctr_unused),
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

  logic [BANKS*TAG_W-1:0]  prf_rd_tag_flat;
  logic [BANKS*PGEN_W-1:0] prf_rd_gen_flat;
  logic [BANKS*TAG_W-1:0]  prf_rsp_tag_flat_unused;
  logic [BANKS*PGEN_W-1:0] prf_rsp_gen_flat_unused;
  logic [BANKS*XLEN-1:0]   prf_rsp_data_flat;

  assign prf_rd_tag_flat = {
    prf_rd_tag3_i[TAG_W-1:0],
    prf_rd_tag2_i[TAG_W-1:0],
    prf_rd_tag1_i[TAG_W-1:0],
    prf_rd_tag0_i[TAG_W-1:0]
  };
  assign prf_rd_gen_flat = {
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
      .rd_tag_i            (prf_rd_tag_flat),
      .rd_gen_i            (prf_rd_gen_flat),
      .rsp_valid_o         (prf_rsp_valid_o),
      .rsp_tag_o           (prf_rsp_tag_flat_unused),
      .rsp_gen_o           (prf_rsp_gen_flat_unused),
      .rsp_data_o          (prf_rsp_data_flat),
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
      .o_conflict_ctr      (prf_conflict_ctr_o),
      .o_mismatch_ctr      (prf_mismatch_ctr_o),
      .o_invalid_ctr       (prf_invalid_ctr_o),
      .o_busy              (prf_busy_o)
  );

  assign prf_rsp_data0_o = prf_rsp_data_flat[0*XLEN +: XLEN];
  assign prf_rsp_data1_o = prf_rsp_data_flat[1*XLEN +: XLEN];
  assign prf_rsp_data2_o = prf_rsp_data_flat[2*XLEN +: XLEN];
  assign prf_rsp_data3_o = prf_rsp_data_flat[3*XLEN +: XLEN];

  // ---------------------------------------------------------------------------
  // 4. Recovery & Rename (u_recovery)
  // ---------------------------------------------------------------------------
  logic [TAG_W-1:0]  rec_alloc_new_tag, rec_alloc_old_tag;
  logic [IGEN_W-1:0] rec_alloc_new_gen, rec_alloc_old_gen;
  logic [TAG_W:0]    rec_free_count;

  mosaic_recovery u_recovery (
      .clk                      (clk),
      .rst                      (rst),
      .alloc_valid              (rec_alloc_valid_i),
      .alloc_rd                 (rec_alloc_rd_i[4:0]),
      .alloc_rob_gen            (rec_alloc_rob_gen_i[S12_REC_ID_W-1:0]),
      .alloc_gen_regress        (),
      .alloc_accepted           (rec_alloc_accepted_o),
      .alloc_squashed           (),
      .alloc_exhausted          (),
      .alloc_is_x0              (),
      .alloc_new_valid          (),
      .alloc_new_tag            (rec_alloc_new_tag),
      .alloc_new_gen            (rec_alloc_new_gen),
      .alloc_old_valid          (),
      .alloc_old_tag            (rec_alloc_old_tag),
      .alloc_old_gen            (rec_alloc_old_gen),
      .alloc_journal_full       (),
      .journal_overflow         (),
      .ckpt_valid               (rec_ckpt_valid_i),
      .ckpt_rob_gen             (rec_ckpt_rob_gen_i[S12_REC_ID_W-1:0]),
      .ckpt_accepted            (),
      .ckpt_refused             (),
      .o_ckpt_depth             (),
      .commit_valid             (rec_commit_valid_i),
      .commit_rd                (rec_commit_rd_i[4:0]),
      .commit_tag               (rec_commit_tag_i[TAG_W-1:0]),
      .commit_gen               (rec_commit_gen_i[IGEN_W-1:0]),
      .commit_accepted          (),
      .commit_x0_dropped        (),
      .rob_retire               (rec_rob_retire_i),
      .wb_valid                 (!ren_use_for_wb_i && wba_ren_wb_valid),
      .wb_tag                   (wba_ren_wb_tag),
      .wb_gen                   (wba_ren_wb_gen),
      .wb_accepted              (rec_wb_accepted),
      .wb_stale                 (rec_wb_stale),
      .wb_duplicate             (rec_wb_duplicate),
      .free_valid               (rec_free_valid_i),
      .free_tag                 (rec_free_tag_i[TAG_W-1:0]),
      .free_gen                 (rec_free_gen_i[IGEN_W-1:0]),
      .free_accepted            (rec_free_accepted_o),
      .free_stale               (rec_free_stale_o),
      .free_double              (rec_free_double_o),
      .redirect0_valid          (rec_redirect0_valid_i),
      .redirect0_rob_gen        (rec_redirect0_rob_gen_i[S12_REC_ID_W-1:0]),
      .redirect0_pc             (rec_redirect0_pc_i),
      .redirect0_is_fault       (rec_redirect0_is_fault_i),
      .redirect1_valid          (1'b0),
      .redirect1_rob_gen        ('0),
      .redirect1_pc             ('0),
      .redirect1_is_fault       (1'b0),
      .redirect_taken           (),
      .redirect_taken_gen       (),
      .redirect_taken_pc        (),
      .redirect_taken_is_fault  (),
      .redirect_stale           (),
      .redirect_killed          (),
      .o_rdq_depth              (),
      .o_redirect_src           (),
      .squash                   (rec_squash_o),
      .retire_block             (),
      .rob_flush_valid          (),
      .o_rob_flush_from_valid   (),
      .o_rob_flush_from         (),
      .o_restore_ckpt           (),
      .cred_req_valid           (1'b0),
      .cred_req_id              ('0),
      .cred_req_conflict        (),
      .cred_req_rob_gen         ('0),
      .cred_req_ok              (),
      .cred_req_full            (),
      .rsp_valid                (1'b0),
      .rsp_id                   ('0),
      .rsp_epoch                ('0),
      .rsp_accepted             (),
      .rsp_dropped_stale        (),
      .rsp_dropped_dup          (),
      .rsp_dropped_orphan       (),
      .credit_return            (),
      .credits_outstanding      (),
      .o_epoch                  (),
      .free_count               (rec_free_count),
      .dbg_free_mask            (),
      .dbg_gen_valid            (),
      .dbg_wb_done              (),
      .dbg_tag_gen              (),
      .dbg_spec_map             (),
      .dbg_cmt_map              (),
      .dbg_tail                 (),
      .dbg_alloc_ptr            (),
      .dbg_j_len                (),
      .dbg_ckpt_valid           (),
      .dbg_ckpt_jmark           (),
      .dbg_ckpt_gen             (),
      .dbg_ckpt_tail            (),
      .dbg_ckpt_alloc_ptr       (),
      .dbg_ckpt_epoch           (),
      .dbg_inexact              (),
      .o_journal_entries        (),
      .o_restores               (),
      .o_ckpt_taken             (),
      .o_credit_returns         (),
      .o_rsp_stale              (),
      .o_prf_entries_o          (),
      .o_tag_w_o                (),
      .o_gen_w_o                (),
      .o_arch_regs_o            (),
      .o_rob_entries_o          (),
      .o_rob_index_w_o          (),
      .o_id_w_o                 (),
      .o_ckpt_depth_w_o         (),
      .o_rdq_depth_w_o          (),
      .o_cred_w_o               (),
      .o_epoch_w_o              (),
      .o_cnt_w_o                (),
      .o_map_w_o                ()
  );

  assign rec_alloc_new_tag_o = {{(32-TAG_W){1'b0}}, rec_alloc_new_tag};
  assign rec_alloc_new_gen_o = {{(32-IGEN_W){1'b0}}, rec_alloc_new_gen};
  assign rec_alloc_old_tag_o = {{(32-TAG_W){1'b0}}, rec_alloc_old_tag};
  assign rec_alloc_old_gen_o = {{(32-IGEN_W){1'b0}}, rec_alloc_old_gen};
  assign rec_wb_accepted_o   = rec_wb_accepted;
  assign rec_wb_stale_o      = rec_wb_stale;
  assign rec_free_count_o    = {{(32-(TAG_W+1)){1'b0}}, rec_free_count};

  // ---------------------------------------------------------------------------
  // 5. Reorder Buffer (u_rob)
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
      .close_valid     (1'b0),
      .close_index     ('0),
      .close_gen       ('0),
      .close_ok        (),
      .close_stale     (),
      .cmp_valid       (wba_rob_cmp_valid),
      .cmp_index       (wba_rob_cmp_index),
      .cmp_gen         (wba_rob_cmp_gen),
      .cmp_uop         (wba_rob_cmp_uop),
      .cmp_exc         (wba_rob_cmp_exc),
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
      .obs_index       ('0),
      .obs_valid       (),
      .obs_gen         (),
      .obs_tag         (),
      .obs_pc          (),
      .obs_num_uops    (),
      .obs_done_mask   (),
      .obs_done_cnt    (),
      .obs_exc         (),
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
  assign rob_retire_ack0_o    = rob_retire_ack[0];
  assign rob_head_valid0_o    = rob_head_valid[0];
  assign rob_head_ready0_o    = rob_head_ready[0];
  assign rob_head_complete0_o = rob_head_complete[0];
  assign rob_head_index0_o    = {{(32-IDX_W){1'b0}}, rob_head_index[0]};
  assign rob_head_gen0_o      = {{(32-RGEN_W){1'b0}}, rob_head_gen[0]};
  assign rob_head_tag0_o      = {{(32-TAG_W){1'b0}}, rob_head_tag[0]};
  assign rob_occupied_o       = {{(32-ROB_OCC_W){1'b0}}, rob_occupied};

  // ---------------------------------------------------------------------------
  // 6. Rename Width Configurations (u_ren1: 1-wide, u_ren2: 2-wide)
  // ---------------------------------------------------------------------------
  localparam int unsigned TB_REN_JLEN_W = $clog2(ROB_ENTRIES + 1);

  logic ren1_alloc_req [0:0];
  logic [4:0] ren1_alloc_rd [0:0];
  logic ren1_alloc_is_fp [0:0];
  logic ren1_alloc_acc [0:0], ren1_alloc_exh [0:0], ren1_alloc_sq [0:0], ren1_alloc_x0 [0:0];
  logic ren1_alloc_nv [0:0], ren1_alloc_ov [0:0];
  logic [TAG_W-1:0] ren1_alloc_nt [0:0], ren1_alloc_ot [0:0];
  logic [IGEN_W-1:0] ren1_alloc_ng [0:0], ren1_alloc_og [0:0];
  logic [BANK_W-1:0] ren1_bias_bank [0:0];
  logic [4:0] ren1_rs_addr [0:2];
  logic ren1_rs_is_fp [0:2];
  logic ren1_rs_x0 [0:2], ren1_rs_rdy [0:2], ren1_rs_byp [0:2];
  logic [TAG_W-1:0] ren1_rs_t [0:2];
  logic [IGEN_W-1:0] ren1_rs_g [0:2];
  logic ren1_cmt_v [0:0], ren1_cmt_fp [0:0], ren1_cmt_acc [0:0], ren1_cmt_x0d [0:0];
  logic [4:0] ren1_cmt_rd [0:0];
  logic [TAG_W-1:0] ren1_cmt_t [0:0];
  logic [IGEN_W-1:0] ren1_cmt_g [0:0];
  logic [TAG_W:0] ren1_fcnt;
  logic [TB_REN_JLEN_W-1:0] ren1_jfcnt;

  assign ren1_alloc_req[0]   = ren1_alloc_req_i;
  assign ren1_alloc_rd[0]    = ren1_alloc_rd_i;
  assign ren1_alloc_is_fp[0] = 1'b0;
  assign ren1_bias_bank[0]   = '0;
  assign ren1_rs_addr[0]     = ren1_rs0_addr_i;
  assign ren1_rs_addr[1]     = ren1_rs1_addr_i;
  assign ren1_rs_addr[2]     = 5'd0;
  assign ren1_rs_is_fp[0]    = 1'b0;
  assign ren1_rs_is_fp[1]    = 1'b0;
  assign ren1_rs_is_fp[2]    = 1'b0;
  assign ren1_cmt_v[0]       = ren1_commit_valid_i;
  assign ren1_cmt_rd[0]      = ren1_commit_rd_i;
  assign ren1_cmt_fp[0]      = 1'b0;
  assign ren1_cmt_t[0]       = ren1_commit_tag_i[TAG_W-1:0];
  assign ren1_cmt_g[0]       = ren1_commit_gen_i[IGEN_W-1:0];

  mosaic_rename #(.LANES(1), .COMMIT_LANES(1)) u_ren1 (
      .clk               (clk),
      .rst               (rst),
      .alloc_req         (ren1_alloc_req),
      .alloc_rd          (ren1_alloc_rd),
      .alloc_is_fp       (ren1_alloc_is_fp),
      .alloc_accepted    (ren1_alloc_acc),
      .alloc_exhausted   (ren1_alloc_exh),
      .alloc_squashed    (ren1_alloc_sq),
      .alloc_is_x0       (ren1_alloc_x0),
      .alloc_new_valid   (ren1_alloc_nv),
      .alloc_new_tag     (ren1_alloc_nt),
      .alloc_new_gen     (ren1_alloc_ng),
      .alloc_old_valid   (ren1_alloc_ov),
      .alloc_old_tag     (ren1_alloc_ot),
      .alloc_old_gen     (ren1_alloc_og),
      .alloc_bias_en     (1'b0),
      .alloc_bias_bank   (ren1_bias_bank),
      .rs_addr           (ren1_rs_addr),
      .rs_is_fp          (ren1_rs_is_fp),
      .rs_is_x0          (ren1_rs_x0),
      .rs_ready          (ren1_rs_rdy),
      .rs_bypass         (ren1_rs_byp),
      .rs_tag            (ren1_rs_t),
      .rs_gen            (ren1_rs_g),
      .wb_valid          (ren1_wb_valid_i),
      .wb_tag            (ren1_wb_tag_i[TAG_W-1:0]),
      .wb_gen            (ren1_wb_gen_i[IGEN_W-1:0]),
      .wb_accepted       (ren1_wb_accepted_o),
      .wb_stale          (ren1_wb_stale_o),
      .wb_duplicate      (ren1_wb_duplicate_o),
      .wb1_valid         (1'b0),
      .wb1_tag           ('0),
      .wb1_gen           ('0),
      .wb1_accepted      (),
      .wb1_stale         (),
      .wb1_duplicate     (),
      .wbx_accepted      (),
      .wbx_stale         (),
      .wbx_duplicate     (),
      .free_valid        (ren1_free_valid_i),
      .free_tag          (ren1_free_tag_i[TAG_W-1:0]),
      .free_gen          (ren1_free_gen_i[IGEN_W-1:0]),
      .free_accepted     (ren1_free_accepted_o),
      .free_stale        (ren1_free_stale_o),
      .free_double       (ren1_free_double_o),
      .commit_valid      (ren1_cmt_v),
      .commit_rd         (ren1_cmt_rd),
      .commit_is_fp      (ren1_cmt_fp),
      .commit_tag        (ren1_cmt_t),
      .commit_gen        (ren1_cmt_g),
      .commit_accepted   (ren1_cmt_acc),
      .commit_x0_dropped (ren1_cmt_x0d),
      .ckpt_valid        (ren1_ckpt_valid_i),
      .squash            (ren1_squash_i),
      .flush_restore     (ren1_flush_restore_i),
      .squash_accepted   (),
      .squash_underflow  (),
      .squash_not_committed(),
      .ckpt_committed    (),
      .journal_overflow  (),
      .free_count        (ren1_fcnt),
      .journal_free_count(ren1_jfcnt),
      .dbg_free_mask     (),
      .dbg_gen_valid     (),
      .dbg_wb_done       (),
      .dbg_tag_gen       (),
      .dbg_spec_map      (),
      .dbg_cmt_map       (),
      .dbg_spec_map_fp   (),
      .dbg_cmt_map_fp    (),
      .dbg_j_len         ()
  );

  assign ren1_alloc_accepted_o      = ren1_alloc_acc[0];
  assign ren1_alloc_exhausted_o     = ren1_alloc_exh[0];
  assign ren1_alloc_new_valid_o     = ren1_alloc_nv[0];
  assign ren1_alloc_new_tag_o       = {{(32-TAG_W){1'b0}}, ren1_alloc_nt[0]};
  assign ren1_alloc_new_gen_o       = {{(32-IGEN_W){1'b0}}, ren1_alloc_ng[0]};
  assign ren1_alloc_old_valid_o     = ren1_alloc_ov[0];
  assign ren1_alloc_old_tag_o       = {{(32-TAG_W){1'b0}}, ren1_alloc_ot[0]};
  assign ren1_alloc_old_gen_o       = {{(32-IGEN_W){1'b0}}, ren1_alloc_og[0]};
  assign ren1_rs0_ready_o           = ren1_rs_rdy[0];
  assign ren1_rs1_ready_o           = ren1_rs_rdy[1];
  assign ren1_rs0_tag_o             = {{(32-TAG_W){1'b0}}, ren1_rs_t[0]};
  assign ren1_rs0_gen_o             = {{(32-IGEN_W){1'b0}}, ren1_rs_g[0]};
  assign ren1_rs1_tag_o             = {{(32-TAG_W){1'b0}}, ren1_rs_t[1]};
  assign ren1_rs1_gen_o             = {{(32-IGEN_W){1'b0}}, ren1_rs_g[1]};
  assign ren1_commit_accepted_o     = ren1_cmt_acc[0];
  assign ren1_free_count_o          = {{(32-(TAG_W+1)){1'b0}}, ren1_fcnt};
  assign ren1_journal_free_count_o  = {{(32-TB_REN_JLEN_W){1'b0}}, ren1_jfcnt};

  // 2-wide rename (u_ren2)
  logic ren2_alloc_req [0:1];
  logic [4:0] ren2_alloc_rd [0:1];
  logic ren2_alloc_is_fp [0:1];
  logic ren2_alloc_acc [0:1], ren2_alloc_exh [0:1], ren2_alloc_sq [0:1], ren2_alloc_x0 [0:1];
  logic ren2_alloc_nv [0:1], ren2_alloc_ov [0:1];
  logic [TAG_W-1:0] ren2_alloc_nt [0:1], ren2_alloc_ot [0:1];
  logic [IGEN_W-1:0] ren2_alloc_ng [0:1], ren2_alloc_og [0:1];
  logic [BANK_W-1:0] ren2_bias_bank [0:1];
  logic [4:0] ren2_rs_addr [0:5];
  logic ren2_rs_is_fp [0:5];
  logic ren2_rs_x0 [0:5], ren2_rs_rdy [0:5], ren2_rs_byp [0:5];
  logic [TAG_W-1:0] ren2_rs_t [0:5];
  logic [IGEN_W-1:0] ren2_rs_g [0:5];
  logic ren2_cmt_v [0:1], ren2_cmt_fp [0:1], ren2_cmt_acc [0:1], ren2_cmt_x0d [0:1];
  logic [4:0] ren2_cmt_rd [0:1];
  logic [TAG_W-1:0] ren2_cmt_t [0:1];
  logic [IGEN_W-1:0] ren2_cmt_g [0:1];
  logic [TAG_W:0] ren2_fcnt;
  logic [TB_REN_JLEN_W-1:0] ren2_jfcnt;

  assign ren2_alloc_req[0]   = ren2_alloc_req0_i;
  assign ren2_alloc_req[1]   = ren2_alloc_req1_i;
  assign ren2_alloc_rd[0]    = ren2_alloc_rd0_i;
  assign ren2_alloc_rd[1]    = ren2_alloc_rd1_i;
  assign ren2_alloc_is_fp[0] = 1'b0;
  assign ren2_alloc_is_fp[1] = 1'b0;
  assign ren2_bias_bank[0]   = ren2_alloc_bias_bank0_i[BANK_W-1:0];
  assign ren2_bias_bank[1]   = ren2_alloc_bias_bank1_i[BANK_W-1:0];
  assign ren2_rs_addr[0]     = ren2_rs0_addr_i;
  assign ren2_rs_addr[1]     = ren2_rs1_addr_i;
  assign ren2_rs_addr[2]     = 5'd0;
  assign ren2_rs_addr[3]     = ren2_rs3_addr_i;
  assign ren2_rs_addr[4]     = ren2_rs4_addr_i;
  assign ren2_rs_addr[5]     = 5'd0;
  for (genvar i = 0; i < 6; i++) begin : g_ren2_fp
    assign ren2_rs_is_fp[i] = 1'b0;
  end
  assign ren2_cmt_v[0]       = ren2_commit_valid0_i;
  assign ren2_cmt_v[1]       = ren2_commit_valid1_i;
  assign ren2_cmt_rd[0]      = ren2_commit_rd0_i;
  assign ren2_cmt_rd[1]      = ren2_commit_rd1_i;
  assign ren2_cmt_fp[0]      = 1'b0;
  assign ren2_cmt_fp[1]      = 1'b0;
  assign ren2_cmt_t[0]       = ren2_commit_tag0_i[TAG_W-1:0];
  assign ren2_cmt_t[1]       = ren2_commit_tag1_i[TAG_W-1:0];
  assign ren2_cmt_g[0]       = ren2_commit_gen0_i[IGEN_W-1:0];
  assign ren2_cmt_g[1]       = ren2_commit_gen1_i[IGEN_W-1:0];

  logic ren2_eff_wb_valid;
  logic [TAG_W-1:0]  ren2_eff_wb_tag;
  logic [IGEN_W-1:0] ren2_eff_wb_gen;
  assign ren2_eff_wb_valid = ren_use_for_wb_i ? wba_ren_wb_valid : ren2_wb_valid_i;
  assign ren2_eff_wb_tag   = ren_use_for_wb_i ? wba_ren_wb_tag   : ren2_wb_tag_i[TAG_W-1:0];
  assign ren2_eff_wb_gen   = ren_use_for_wb_i ? wba_ren_wb_gen   : ren2_wb_gen_i[IGEN_W-1:0];

  mosaic_rename #(.LANES(2), .COMMIT_LANES(2)) u_ren2 (
      .clk               (clk),
      .rst               (rst),
      .alloc_req         (ren2_alloc_req),
      .alloc_rd          (ren2_alloc_rd),
      .alloc_is_fp       (ren2_alloc_is_fp),
      .alloc_accepted    (ren2_alloc_acc),
      .alloc_exhausted   (ren2_alloc_exh),
      .alloc_squashed    (ren2_alloc_sq),
      .alloc_is_x0       (ren2_alloc_x0),
      .alloc_new_valid   (ren2_alloc_nv),
      .alloc_new_tag     (ren2_alloc_nt),
      .alloc_new_gen     (ren2_alloc_ng),
      .alloc_old_valid   (ren2_alloc_ov),
      .alloc_old_tag     (ren2_alloc_ot),
      .alloc_old_gen     (ren2_alloc_og),
      .alloc_bias_en     (ren2_alloc_bias_en_i),
      .alloc_bias_bank   (ren2_bias_bank),
      .rs_addr           (ren2_rs_addr),
      .rs_is_fp          (ren2_rs_is_fp),
      .rs_is_x0          (ren2_rs_x0),
      .rs_ready          (ren2_rs_rdy),
      .rs_bypass         (ren2_rs_byp),
      .rs_tag            (ren2_rs_t),
      .rs_gen            (ren2_rs_g),
      .wb_valid          (ren2_eff_wb_valid),
      .wb_tag            (ren2_eff_wb_tag),
      .wb_gen            (ren2_eff_wb_gen),
      .wb_accepted       (ren2_wb_accepted),
      .wb_stale          (ren2_wb_stale),
      .wb_duplicate      (ren2_wb_duplicate),
      .wb1_valid         (1'b0),
      .wb1_tag           ('0),
      .wb1_gen           ('0),
      .wb1_accepted      (),
      .wb1_stale         (),
      .wb1_duplicate     (),
      .wbx_accepted      (),
      .wbx_stale         (),
      .wbx_duplicate     (),
      .free_valid        (ren2_free_valid_i),
      .free_tag          (ren2_free_tag_i[TAG_W-1:0]),
      .free_gen          (ren2_free_gen_i[IGEN_W-1:0]),
      .free_accepted     (ren2_free_accepted_o),
      .free_stale        (ren2_free_stale_o),
      .free_double       (ren2_free_double_o),
      .commit_valid      (ren2_cmt_v),
      .commit_rd         (ren2_cmt_rd),
      .commit_is_fp      (ren2_cmt_fp),
      .commit_tag        (ren2_cmt_t),
      .commit_gen        (ren2_cmt_g),
      .commit_accepted   (ren2_cmt_acc),
      .commit_x0_dropped (ren2_cmt_x0d),
      .ckpt_valid        (ren2_ckpt_valid_i),
      .squash            (ren2_squash_i),
      .flush_restore     (ren2_flush_restore_i),
      .squash_accepted   (),
      .squash_underflow  (),
      .squash_not_committed(),
      .ckpt_committed    (),
      .journal_overflow  (),
      .free_count        (ren2_fcnt),
      .journal_free_count(ren2_jfcnt),
      .dbg_free_mask     (),
      .dbg_gen_valid     (),
      .dbg_wb_done       (),
      .dbg_tag_gen       (),
      .dbg_spec_map      (),
      .dbg_cmt_map       (),
      .dbg_spec_map_fp   (),
      .dbg_cmt_map_fp    (),
      .dbg_j_len         ()
  );

  assign ren2_alloc_accepted0_o     = ren2_alloc_acc[0];
  assign ren2_alloc_accepted1_o     = ren2_alloc_acc[1];
  assign ren2_alloc_exhausted0_o    = ren2_alloc_exh[0];
  assign ren2_alloc_exhausted1_o    = ren2_alloc_exh[1];
  assign ren2_alloc_new_valid0_o    = ren2_alloc_nv[0];
  assign ren2_alloc_new_valid1_o    = ren2_alloc_nv[1];
  assign ren2_alloc_new_tag0_o      = {{(32-TAG_W){1'b0}}, ren2_alloc_nt[0]};
  assign ren2_alloc_new_tag1_o      = {{(32-TAG_W){1'b0}}, ren2_alloc_nt[1]};
  assign ren2_alloc_new_gen0_o      = {{(32-IGEN_W){1'b0}}, ren2_alloc_ng[0]};
  assign ren2_alloc_new_gen1_o      = {{(32-IGEN_W){1'b0}}, ren2_alloc_ng[1]};
  assign ren2_alloc_old_valid0_o    = ren2_alloc_ov[0];
  assign ren2_alloc_old_valid1_o    = ren2_alloc_ov[1];
  assign ren2_alloc_old_tag0_o      = {{(32-TAG_W){1'b0}}, ren2_alloc_ot[0]};
  assign ren2_alloc_old_tag1_o      = {{(32-TAG_W){1'b0}}, ren2_alloc_ot[1]};
  assign ren2_alloc_old_gen0_o      = {{(32-IGEN_W){1'b0}}, ren2_alloc_og[0]};
  assign ren2_alloc_old_gen1_o      = {{(32-IGEN_W){1'b0}}, ren2_alloc_og[1]};
  assign ren2_rs0_ready_o           = ren2_rs_rdy[0];
  assign ren2_rs1_ready_o           = ren2_rs_rdy[1];
  assign ren2_rs3_ready_o           = ren2_rs_rdy[3];
  assign ren2_rs4_ready_o           = ren2_rs_rdy[4];
  assign ren2_rs3_bypass_o          = ren2_rs_byp[3];
  assign ren2_rs4_bypass_o          = ren2_rs_byp[4];
  assign ren2_rs0_tag_o             = {{(32-TAG_W){1'b0}}, ren2_rs_t[0]};
  assign ren2_rs0_gen_o             = {{(32-IGEN_W){1'b0}}, ren2_rs_g[0]};
  assign ren2_rs1_tag_o             = {{(32-TAG_W){1'b0}}, ren2_rs_t[1]};
  assign ren2_rs1_gen_o             = {{(32-IGEN_W){1'b0}}, ren2_rs_g[1]};
  assign ren2_rs3_tag_o             = {{(32-TAG_W){1'b0}}, ren2_rs_t[3]};
  assign ren2_rs3_gen_o             = {{(32-IGEN_W){1'b0}}, ren2_rs_g[3]};
  assign ren2_rs4_tag_o             = {{(32-TAG_W){1'b0}}, ren2_rs_t[4]};
  assign ren2_rs4_gen_o             = {{(32-IGEN_W){1'b0}}, ren2_rs_g[4]};
  assign ren2_wb_accepted_o         = ren2_wb_accepted;
  assign ren2_wb_stale_o            = ren2_wb_stale;
  assign ren2_wb_duplicate_o        = ren2_wb_duplicate;
  assign ren2_commit_accepted0_o    = ren2_cmt_acc[0];
  assign ren2_commit_accepted1_o    = ren2_cmt_acc[1];
  assign ren2_free_count_o          = {{(32-(TAG_W+1)){1'b0}}, ren2_fcnt};
  assign ren2_journal_free_count_o  = {{(32-TB_REN_JLEN_W){1'b0}}, ren2_jfcnt};

  // ---------------------------------------------------------------------------
  // 7. Result FIFO (u_rfifo, 3 producers into 2 slots)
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

  logic [RF_PRODUCERS-1:0]            rf_p_valid, rf_p_ready;
  logic [RF_PRODUCERS*RF_ENTRY_W-1:0] rf_p_pay;
  logic [RF_ENTRY_W-1:0]              rf_c_pay;
  logic [RF_CNT_W-1:0]                rf_count;

  always_comb begin
    rf_p_valid = '0;
    rf_p_pay   = '0;
    for (int unsigned p = 0; p < 3 && p < RF_PRODUCERS; p++) begin
      rf_p_valid[p] = rfifo_p_valid_i[p];
      rf_p_pay[p*RF_ENTRY_W +: RF_ENTRY_W] = {
        rfifo_p_rob_index_i[p][IDX_W-1:0],
        rfifo_p_rob_gen_i[p][RGEN_W-1:0],
        rfifo_p_uop_index_i[p][UOP_W-1:0],
        rfifo_p_data_i[p],
        rfifo_p_exc_i[p],
        64'd2,
        64'hBAD0_0000_0000_0000
      };
    end
  end

  for (genvar p = 0; p < 3; p++) begin : g_rfifo_rdy
    if (p < RF_PRODUCERS) begin : g_p_in
      assign rfifo_p_ready_o[p] = rf_p_ready[p];
    end else begin : g_p_out
      assign rfifo_p_ready_o[p] = 1'b0;
    end
  end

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

  assign rfifo_c_exc_o         = rf_c_pay[2*XLEN];
  assign rfifo_c_data_o        = rf_c_pay[RF_OFF_DATA +: XLEN];
  assign rfifo_c_uop_index_o   = {{(32-UOP_W){1'b0}}, rf_c_pay[RF_OFF_UOP +: UOP_W]};
  assign rfifo_c_rob_gen_o     = {{(32-RGEN_W){1'b0}}, rf_c_pay[RF_OFF_GEN +: RGEN_W]};
  assign rfifo_c_rob_index_o   = {{(32-IDX_W){1'b0}}, rf_c_pay[RF_OFF_INDEX +: IDX_W]};
  assign rfifo_count_o         = {{(32-RF_CNT_W){1'b0}}, rf_count};
  assign rfifo_entries_param_o = 32'(RF_ENTRIES);

  // ---------------------------------------------------------------------------
  // 8. Remote Execution Link (u_rlink)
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

  assign rlink_rem_req_lid_o = {{(32-RL_LID_W){1'b0}}, rl_rem_req_payload[RL_REQ_BODY +: RL_LID_W]};
  assign rlink_rsp_val_o     = rl_rsp_payload[(RL_ID_W+RL_DST_W) +: XLEN];

  // ---------------------------------------------------------------------------
  // 9. Issue Queue (u_iq)
  // ---------------------------------------------------------------------------
  logic [IQ_UOP_W-1:0]           iq_ins_uop;
  mosaic_uop_pkg::uop_meta_t     iq_ins_meta;
  logic [IQ_GRANTS-1:0]          iq_grant_enable, iq_grant_valid, iq_grant_ready;
  logic [IQ_UOP_W-1:0]           iq_grant_uop     [IQ_GRANTS];
  mosaic_uop_pkg::uop_meta_t     iq_grant_meta    [IQ_GRANTS];
  logic [XLEN-1:0]               iq_grant_imm     [IQ_GRANTS];
  logic [XLEN-1:0]               iq_grant_a       [IQ_GRANTS];
  logic [XLEN-1:0]               iq_grant_b       [IQ_GRANTS];
  logic [XLEN-1:0]               iq_grant_c       [IQ_GRANTS];
  logic [TAG_W-1:0]              iq_grant_dst_tag [IQ_GRANTS];
  logic [IGEN_W-1:0]             iq_grant_dst_gen [IQ_GRANTS];
  logic [$clog2(IQ_DEPTH)-1:0]   iq_grant_index   [IQ_GRANTS];
  logic [$clog2(IQ_DEPTH+1)-1:0] iq_count;

  assign iq_ins_uop = {
    iq_ins_rob_index_i[IDX_W-1:0],
    iq_ins_rob_gen_i[RGEN_W-1:0],
    iq_ins_uop_index_i[UOP_W-1:0]
  };
  assign iq_ins_meta        = '0;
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
      .wu_valid       (iq_wu_override_i ? iq_wu_valid_i : wba_wu_valid),
      .wu_tag         (iq_wu_override_i ? iq_wu_tag_i[TAG_W-1:0] : wba_wu_tag),
      .wu_gen         (iq_wu_override_i ? iq_wu_gen_i[IGEN_W-1:0] : wba_wu_gen),
      .wu_val         (iq_wu_override_i ? iq_wu_val_i : wba_wu_val),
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
      .o_dst_conflict (),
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
      .o_wu_matched   (),
      .o_wu_dup       (),
      .o_wu_stale     (),
      .o_wu_miss      (),
      .o_wu2_matched  ()
  );

  assign iq_grant_valid_o     = iq_grant_valid[0];
  assign iq_grant_a_o         = iq_grant_a[0];
  assign iq_grant_b_o         = iq_grant_b[0];
  assign iq_grant_rob_index_o = {{(32-IDX_W){1'b0}}, iq_grant_uop[0][UOP_W+RGEN_W +: IDX_W]};
  assign iq_grant_dst_tag_o   = {{(32-TAG_W){1'b0}}, iq_grant_dst_tag[0]};
  assign iq_count_o           = {{(32-$clog2(IQ_DEPTH+1)){1'b0}}, iq_count};
  assign iq_entries_param_o   = 32'(IQ_DEPTH);

  // ---------------------------------------------------------------------------
  // 10. Lease Allocator (u_lease)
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

  logic [LS_REQ_COUNT-1:0]                    ls_req_ready;
  logic [LS_REQ_COUNT*LS_LEASE_W-1:0]         ls_grant_id;
  logic [LS_REQ_COUNT*LS_POOLS*LS_SLOT_W-1:0] ls_grant_slot_unused;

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
      .o_occ                    (),
      .o_occ_count_alu          (),
      .o_occ_count_md           (),
      .o_occ_count_wb           (),
      .o_occ_count_net          (),
      .o_lease_live             (),
      .o_lease_used             (),
      .o_lease_end_kind         (),
      .o_lease_gen              (),
      .o_lease_mask             (),
      .o_lease_slot             (),
      .o_rr                     (),
      .o_grant_count            (lease_grant_count_o),
      .o_rel_ok_count           (lease_rel_ok_count_o),
      .o_can_ok_count           (lease_can_ok_count_o),
      .o_rel_stale_count        (),
      .o_can_stale_count        (),
      .o_rel_repeat_count       (),
      .o_can_repeat_count       (),
      .o_rel_after_cancel_count (),
      .o_can_after_release_count(),
      .o_live_count             (lease_live_count_o),
      .o_req_count              (),
      .o_pools                  (),
      .o_leases                 (lease_slots_param_o),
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

  // ---------------------------------------------------------------------------
  // 11. Owner FSM (u_owner)
  // ---------------------------------------------------------------------------
  localparam int unsigned FSM_GEN_W = $clog2(ROB_ENTRIES) + 1;
  logic [2:0]           owner_state;
  logic [FSM_GEN_W-1:0] owner_gen;

  mosaic_owner_fsm u_owner (
      .clk                    (clk),
      .rst                    (rst),
      .ctrl_valid             (owner_ctrl_valid_i),
      .ctrl_seq               (owner_ctrl_seq_i),
      .ctrl_ready             (owner_ctrl_ready_o),
      .ctrl_ok                (owner_ctrl_ok_o),
      .ctrl_dup               (),
      .ctrl_reject            (),
      .ack_valid              (owner_ack_valid_i),
      .ack_req                (owner_ack_req_o),
      .ack_ok                 (),
      .ack_unexpected         (),
      .uop_new                (owner_uop_new_i),
      .uop_done               (owner_uop_done_i),
      .res_new                (owner_res_new_i),
      .res_done               (owner_res_done_i),
      .crd_new                (owner_crd_new_i),
      .crd_done               (owner_crd_done_i),
      .o_state                (owner_state),
      .o_stop_admit           (owner_stop_admit_o),
      .o_busy                 (owner_busy_o),
      .o_publish              (owner_publish_o),
      .o_owner_gen            (owner_gen),
      .o_old_gen              (),
      .o_new_gen              (),
      .o_cnt_uop              (),
      .o_cnt_res              (),
      .o_cnt_crd              (),
      .o_drain_cycles         (),
      .o_drain_stall          (owner_drain_stall_o),
      .o_ctrl_ok_count        (),
      .o_ctrl_dup_count       (),
      .o_ctrl_reject_count    (),
      .o_ack_ok_count         (),
      .o_ack_unexpected_count (),
      .o_admit_after_stop_count(),
      .o_settle_unmatched_count(),
      .o_publish_count        (),
      .o_abort_count          (owner_abort_count_o),
      .o_gen_w                (),
      .o_cnt_w                (),
      .o_seq_w                (),
      .o_drain_limit          (),
      .o_states               ()
  );

  assign owner_state_o = {29'd0, owner_state};
  assign owner_gen_o   = {{(32-FSM_GEN_W){1'b0}}, owner_gen};

  // ---------------------------------------------------------------------------
  // 12. Quota-Bounded Service Arbiter (u_arb)
  // ---------------------------------------------------------------------------
  logic [3:0][7:0]  arb_req_src_flat;
  logic [1:0]       arb_srv_class_w;
  logic [7:0]       arb_srv_src_w;
  logic [3:0][31:0] arb_used_flat;
  logic [3:0][31:0] arb_pend_flat;
  logic [3:0][31:0] arb_quota_flat;
  logic [31:0]      arb_classes_unused;

  assign arb_req_src_flat = {
    arb_req_src3_i[7:0],
    arb_req_src2_i[7:0],
    arb_req_src1_i[7:0],
    arb_req_src0_i[7:0]
  };

  mosaic_arbiter u_arb (
      .clk                  (clk),
      .rst                  (rst),
      .req_valid            (arb_req_valid_i),
      .req_ready            (arb_req_ready_o),
      .req_src              (arb_req_src_flat),
      .srv_go               (arb_srv_go_o),
      .srv_class            (arb_srv_class_w),
      .srv_src              (arb_srv_src_w),
      .srv_busy             (arb_srv_busy_i),
      .o_window_index       (arb_window_index_o),
      .o_window_grants      (arb_window_grants_o),
      .o_used               (arb_used_flat),
      .o_pend_count         (arb_pend_flat),
      .o_grant_ctr          (arb_grant_ctr_o),
      .o_escape_ctr         (arb_escape_ctr_o),
      .o_accept_ctr         (arb_accept_ctr_o),
      .o_refuse_ctr         (arb_refuse_ctr_o),
      .o_stall_ctr          (arb_stall_ctr_o),
      .o_drop_ctr           (arb_drop_ctr_o),
      .o_busy_run_max       (arb_busy_run_max_o),
      .o_assumption_violated(arb_assumption_violated_o),
      .o_classes            (arb_classes_unused),
      .o_window             (arb_window_param_o),
      .o_d_max              (arb_d_max_param_o),
      .o_depth              (arb_depth_param_o),
      .o_quota              (arb_quota_flat)
  );

  assign arb_srv_class_o    = {30'd0, arb_srv_class_w};
  assign arb_srv_src_o      = {24'd0, arb_srv_src_w};
  assign arb_used0_o        = arb_used_flat[0];
  assign arb_used1_o        = arb_used_flat[1];
  assign arb_used2_o        = arb_used_flat[2];
  assign arb_used3_o        = arb_used_flat[3];
  assign arb_pend0_o        = arb_pend_flat[0];
  assign arb_pend1_o        = arb_pend_flat[1];
  assign arb_pend2_o        = arb_pend_flat[2];
  assign arb_pend3_o        = arb_pend_flat[3];
  assign arb_quota0_param_o = arb_quota_flat[0];
  assign arb_quota1_param_o = arb_quota_flat[1];
  assign arb_quota2_param_o = arb_quota_flat[2];
  assign arb_quota3_param_o = arb_quota_flat[3];

endmodule : mosaic_stage12_invariants_tb

`resetall
`default_nettype wire
/* verilator lint_on MODDUP */
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
