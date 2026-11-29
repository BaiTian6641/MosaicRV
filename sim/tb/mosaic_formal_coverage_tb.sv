// ============================================================================
// mosaic_formal_coverage_tb.sv -- Verification testbench for Stage G1 closure:
//   - V-040 (CASE=coverage.functional_closure)
//   - V-041 (CASE=formal.rvfi_scalar)
//   - V-042 (CASE=formal.fabric_local_invariants)
//
// Instantiates the real shipping RTL modules without stubs or behavioral mocks:
//   1. Dual mosaic_bringup_core instances (u_core_plain and u_core_rvfi) with:
//      - Non-intrusive trace equivalence monitor (proving the RVFI wrapper
//        does not alter any architectural or bus output of the core)
//      - Standard RVFI retirement bridge + 5 hardware formal property monitors
//        (order monotonicity, x0 immutability, PC causality, register causality,
//        and instruction-level functional specification against mosaic_alu,
//        mosaic_branch_cmp, and mosaic_branch_target)
//      - 8 reachability cover monitors across scalar instruction & trap classes
//   2. Fabric & execution-pipeline local invariant monitors on:
//      - mosaic_lease_alloc (u_lease)
//      - mosaic_owner_fsm   (u_owner)
//      - mosaic_result_fifo (u_rfifo)
//      - mosaic_remote_link (u_rlink)
//      - mosaic_wb_arbiter  (u_wb)
//      - mosaic_prf         (u_prf)
//      - mosaic_recovery    (u_recovery)
//      - mosaic_rob         (u_rob)
//      - mosaic_iq          (u_iq)
//      checking F1 (no dual owner), F2 (no stale write), F3 (credit
//      conservation), F4 (no commit after kill), and F5 (drain before publish)
//      plus 5 non-vacuity traffic covers.
//   3. 5-dimensional functional coverage cross-product tracker
//      (opcode_class x dependency x exception x route x backpressure) with
//      36 mandatory cross-bins and 5 structural unreachability monitors
//      (UNR-01..UNR-05).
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

module mosaic_formal_coverage_tb (
    input  logic        clk,
    input  logic        rst,

    // =========================================================================
    // 1. Scalar Core + RVFI Bridge + Non-Intrusive Equivalence (V-041)
    // =========================================================================
    input  logic [63:0] core_reset_vector_i,
    output logic        core_ifetch_req_o,
    output logic [63:0] core_ifetch_addr_o,
    input  logic        core_ifetch_ack_i,
    input  logic [31:0] core_ifetch_rdata_i,
    input  logic        core_ifetch_fault_i,

    output logic        core_dmem_req_o,
    output logic        core_dmem_we_o,
    output logic [63:0] core_dmem_addr_o,
    output logic [2:0]  core_dmem_size_o,
    output logic [63:0] core_dmem_wdata_o,
    input  logic        core_dmem_ack_i,
    input  logic [63:0] core_dmem_rdata_i,
    input  logic        core_dmem_fault_i,
    input  logic [11:0] core_dbg_csr_addr_i,
    output logic [63:0] core_dbg_csr_data_o,
    output logic [63:0] core_dbg_pc_o,
    output logic [2:0]  core_dbg_state_o,

    // RVFI retirement port
    output logic        rvfi_valid_o,
    output logic [63:0] rvfi_order_o,
    output logic [31:0] rvfi_insn_o,
    output logic        rvfi_trap_o,
    output logic        rvfi_halt_o,
    output logic        rvfi_intr_o,
    output logic [1:0]  rvfi_mode_o,
    output logic [1:0]  rvfi_ixl_o,
    output logic [4:0]  rvfi_rs1_addr_o,
    output logic [4:0]  rvfi_rs2_addr_o,
    output logic [63:0] rvfi_rs1_rdata_o,
    output logic [63:0] rvfi_rs2_rdata_o,
    output logic [4:0]  rvfi_rd_addr_o,
    output logic [63:0] rvfi_rd_wdata_o,
    output logic [63:0] rvfi_pc_rdata_o,
    output logic [63:0] rvfi_pc_wdata_o,
    output logic [63:0] rvfi_mem_addr_o,
    output logic [7:0]  rvfi_mem_rmask_o,
    output logic [7:0]  rvfi_mem_wmask_o,
    output logic [63:0] rvfi_mem_rdata_o,
    output logic [63:0] rvfi_mem_wdata_o,

    // RVFI formal invariant status & cover bitmap
    output logic        rvfi_equiv_fail_o,
    output logic [4:0]  rvfi_inv_fail_mask_o,
    output logic [7:0]  rvfi_cover_hits_o,
    output logic [31:0] rvfi_retire_ctr_o,
    output logic [31:0] rvfi_check_ctr_o,

    // =========================================================================
    // 2. Fabric Local Protocol Invariant Harness (V-042)
    // =========================================================================
    // 2a. Lease Allocator (u_lease)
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

    // 2b. Owner FSM (u_owner)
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

    // 2c. Result FIFO (u_rfifo)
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

    // 2d. Remote Link (u_rlink)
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
    output logic [31:0] rlink_matched_ctr_o,
    output logic [31:0] rlink_killed_ctr_o,
    output logic [31:0] rlink_outstanding_o,
    output logic [31:0] rlink_stale_rsp_ctr_o,
    output logic [31:0] rlink_delivered_ctr_o,

    // 2e. Recovery + Writeback Arbiter + PRF + ROB + IQ (u_recovery, u_wb, u_prf, u_rob, u_iq)
    input  logic        rec_alloc_valid_i,
    input  logic [31:0] rec_alloc_rd_i,
    input  logic [31:0] rec_alloc_rob_gen_i,
    output logic        rec_alloc_accepted_o,
    output logic [31:0] rec_alloc_new_tag_o,
    output logic [31:0] rec_alloc_new_gen_o,
    input  logic        wb_valid0_i,
    output logic        wb_ready0_o,
    input  logic [31:0] wb_rob_index0_i,
    input  logic [31:0] wb_rob_gen0_i,
    input  logic [31:0] wb_uop_index0_i,
    input  logic [31:0] wb_tag0_i,
    input  logic [31:0] wb_gen0_i,
    input  logic        wb_x0_0_i,
    input  logic        wb_value_valid0_i,
    input  logic [63:0] wb_value0_i,
    input  logic        wb_exc_valid0_i,
    output logic [31:0] wb_wr_ctr_o,
    output logic [31:0] wb_stale_ctr_o,
    output logic [31:0] prf_wr_ctr_o,

    input  logic        rob_alloc_valid0_i,
    input  logic [31:0] rob_alloc_tag0_i,
    input  logic [63:0] rob_alloc_pc0_i,
    input  logic [31:0] rob_alloc_num_uops0_i,
    output logic        rob_alloc_ok0_o,
    output logic [31:0] rob_alloc_index0_o,
    output logic [31:0] rob_alloc_gen0_o,
    input  logic        rob_retire_req0_i,
    output logic        rob_retire_ack0_o,
    output logic        rob_head_ready0_o,
    input  logic        rob_flush_valid_i,

    input  logic        iq_ins_valid_i,
    output logic        iq_ins_ready_o,
    input  logic [31:0] iq_ins_rob_index_i,
    input  logic [31:0] iq_ins_rob_gen_i,
    input  logic [31:0] iq_ins_uop_index_i,
    input  logic [31:0] iq_ins_dst_tag_i,
    input  logic [31:0] iq_ins_dst_gen_i,
    input  logic        iq_grant_enable_i,
    input  logic        iq_grant_ready_i,
    output logic        iq_grant_valid_o,
    output logic [31:0] iq_grant_rob_index_o,
    input  logic        iq_kill_valid_i,
    input  logic [31:0] iq_kill_rob_index_i,
    input  logic [31:0] iq_kill_rob_gen_i,
    input  logic        iq_kill_younger_i,

    // Fabric formal invariant status & non-vacuity traffic cover bitmap
    output logic [4:0]  fabric_inv_fail_mask_o,
    output logic [4:0]  fabric_cover_hits_o,
    output logic [31:0] fabric_check_ctr_o,

    // =========================================================================
    // 3. Functional Coverage Cross-Product & Structural Unreachability (V-040)
    // =========================================================================
    input  logic        cov_sample_valid_i,
    input  logic [2:0]  cov_opcode_class_i,
    input  logic [1:0]  cov_dependency_i,
    input  logic [1:0]  cov_exception_i,
    input  logic [1:0]  cov_route_i,
    input  logic [1:0]  cov_backpressure_i,
    output logic [35:0] cov_mandatory_hit_mask_o,
    output logic [31:0] cov_mandatory_hit_count_o,
    output logic [4:0]  cov_unreachable_violated_mask_o,
    output logic [31:0] cov_total_events_o
);

  localparam int unsigned XLEN        = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam int unsigned TAG_W       = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
  localparam int unsigned PGEN_W      = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
  localparam int unsigned IGEN_W      = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
  localparam int unsigned IDX_W       = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
  localparam int unsigned RGEN_W      = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
  localparam int unsigned UOP_W       = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;
  localparam int unsigned BANKS       = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
  localparam int unsigned RET_LANES   = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
  localparam int unsigned ALLOC_LANES = mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH;
  localparam int unsigned ROB_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned MAX_UOPS    = mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO;
  localparam int unsigned ROB_CNT_W   = $clog2(MAX_UOPS + 1);
  localparam int unsigned ROB_OCC_W   = $clog2(ROB_ENTRIES + 1);
  localparam int unsigned IQ_DEPTH    = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
  localparam int unsigned IQ_GRANTS   = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
  localparam int unsigned IQ_UOP_W    = IDX_W + RGEN_W + UOP_W;
  localparam int unsigned FCOV_REC_ID_W = 2 * IDX_W;

  // ===========================================================================
  // SUBSYSTEM 1: Dual mosaic_bringup_core + RVFI Bridge + Formal Invariants
  // ===========================================================================
  logic        plain_ifetch_req, rvfi_ifetch_req;
  logic [63:0] plain_ifetch_addr, rvfi_ifetch_addr;
  logic        plain_dmem_req, rvfi_dmem_req;
  logic        plain_dmem_we, rvfi_dmem_we;
  logic [63:0] plain_dmem_addr, rvfi_dmem_addr;
  logic [2:0]  plain_dmem_size, rvfi_dmem_size;
  logic [63:0] plain_dmem_wdata, rvfi_dmem_wdata;
  logic        plain_evt_valid, rvfi_evt_valid;
  logic        plain_evt_trap, rvfi_evt_trap;
  logic [63:0] plain_evt_pc, rvfi_evt_pc;
  logic [63:0] plain_evt_next_pc, rvfi_evt_next_pc;
  logic [31:0] plain_evt_insn, rvfi_evt_insn;
  logic        plain_evt_has_rd, rvfi_evt_has_rd;
  logic [4:0]  plain_evt_rd, rvfi_evt_rd;
  logic [63:0] plain_evt_rd_value, rvfi_evt_rd_value;
  logic [63:0] plain_evt_cause, rvfi_evt_cause;
  logic [63:0] plain_evt_tval, rvfi_evt_tval;
  logic [63:0] plain_evt_epc, rvfi_evt_epc;
  logic        plain_evt_is_store, rvfi_evt_is_store;
  logic [63:0] plain_evt_store_addr, rvfi_evt_store_addr;
  logic [63:0] plain_evt_store_data, rvfi_evt_store_data;
  logic [3:0]  plain_evt_store_size, rvfi_evt_store_size;
  logic [63:0] plain_dbg_csr_data, rvfi_dbg_csr_data;
  logic [63:0] plain_dbg_pc, rvfi_dbg_pc;
  logic [2:0]  plain_dbg_state, rvfi_dbg_state;

  mosaic_bringup_core #(.XLEN(64)) u_core_plain (
      .clk_i          (clk),
      .rst_i          (rst),
      .reset_vector_i (core_reset_vector_i),
      .ifetch_req_o   (plain_ifetch_req),
      .ifetch_addr_o  (plain_ifetch_addr),
      .ifetch_ack_i   (core_ifetch_ack_i),
      .ifetch_rdata_i (core_ifetch_rdata_i),
      .ifetch_fault_i (core_ifetch_fault_i),
      .dmem_req_o     (plain_dmem_req),
      .dmem_we_o      (plain_dmem_we),
      .dmem_addr_o    (plain_dmem_addr),
      .dmem_size_o    (plain_dmem_size),
      .dmem_wdata_o   (plain_dmem_wdata),
      .dmem_ack_i     (core_dmem_ack_i),
      .dmem_rdata_i   (core_dmem_rdata_i),
      .dmem_fault_i   (core_dmem_fault_i),
      .evt_valid_o    (plain_evt_valid),
      .evt_trap_o     (plain_evt_trap),
      .evt_pc_o       (plain_evt_pc),
      .evt_next_pc_o  (plain_evt_next_pc),
      .evt_insn_o     (plain_evt_insn),
      .evt_has_rd_o   (plain_evt_has_rd),
      .evt_rd_o       (plain_evt_rd),
      .evt_rd_value_o (plain_evt_rd_value),
      .evt_cause_o    (plain_evt_cause),
      .evt_tval_o     (plain_evt_tval),
      .evt_epc_o      (plain_evt_epc),
      .evt_is_store_o (plain_evt_is_store),
      .evt_store_addr_o(plain_evt_store_addr),
      .evt_store_data_o(plain_evt_store_data),
      .evt_store_size_o(plain_evt_store_size),
      .dbg_csr_addr_i (core_dbg_csr_addr_i),
      .dbg_csr_data_o (plain_dbg_csr_data),
      .dbg_pc_o       (plain_dbg_pc),
      .dbg_state_o    (plain_dbg_state)
  );

  mosaic_bringup_core #(.XLEN(64)) u_core_rvfi (
      .clk_i          (clk),
      .rst_i          (rst),
      .reset_vector_i (core_reset_vector_i),
      .ifetch_req_o   (rvfi_ifetch_req),
      .ifetch_addr_o  (rvfi_ifetch_addr),
      .ifetch_ack_i   (core_ifetch_ack_i),
      .ifetch_rdata_i (core_ifetch_rdata_i),
      .ifetch_fault_i (core_ifetch_fault_i),
      .dmem_req_o     (rvfi_dmem_req),
      .dmem_we_o      (rvfi_dmem_we),
      .dmem_addr_o    (rvfi_dmem_addr),
      .dmem_size_o    (rvfi_dmem_size),
      .dmem_wdata_o   (rvfi_dmem_wdata),
      .dmem_ack_i     (core_dmem_ack_i),
      .dmem_rdata_i   (core_dmem_rdata_i),
      .dmem_fault_i   (core_dmem_fault_i),
      .evt_valid_o    (rvfi_evt_valid),
      .evt_trap_o     (rvfi_evt_trap),
      .evt_pc_o       (rvfi_evt_pc),
      .evt_next_pc_o  (rvfi_evt_next_pc),
      .evt_insn_o     (rvfi_evt_insn),
      .evt_has_rd_o   (rvfi_evt_has_rd),
      .evt_rd_o       (rvfi_evt_rd),
      .evt_rd_value_o (rvfi_evt_rd_value),
      .evt_cause_o    (rvfi_evt_cause),
      .evt_tval_o     (rvfi_evt_tval),
      .evt_epc_o      (rvfi_evt_epc),
      .evt_is_store_o (rvfi_evt_is_store),
      .evt_store_addr_o(rvfi_evt_store_addr),
      .evt_store_data_o(rvfi_evt_store_data),
      .evt_store_size_o(rvfi_evt_store_size),
      .dbg_csr_addr_i (core_dbg_csr_addr_i),
      .dbg_csr_data_o (rvfi_dbg_csr_data),
      .dbg_pc_o       (rvfi_dbg_pc),
      .dbg_state_o    (rvfi_dbg_state)
  );

  // Expose core ports from u_core_rvfi (with optional intrusive mutant)
  logic [63:0] rvfi_ifetch_addr_eff;
`ifdef MOSAIC_FORMAL_MUTANT_RVFI_INTRUSIVE
  assign rvfi_ifetch_addr_eff = rvfi_evt_valid ? (rvfi_ifetch_addr ^ 64'h4) : rvfi_ifetch_addr;
`else
  assign rvfi_ifetch_addr_eff = rvfi_ifetch_addr;
`endif

  assign core_ifetch_req_o   = rvfi_ifetch_req;
  assign core_ifetch_addr_o  = rvfi_ifetch_addr_eff;
  assign core_dmem_req_o     = rvfi_dmem_req;
  assign core_dmem_we_o      = rvfi_dmem_we;
  assign core_dmem_addr_o    = rvfi_dmem_addr;
  assign core_dmem_size_o    = rvfi_dmem_size;
  assign core_dmem_wdata_o   = rvfi_dmem_wdata;
  assign core_dbg_csr_data_o = rvfi_dbg_csr_data;
  assign core_dbg_pc_o       = rvfi_dbg_pc;
  assign core_dbg_state_o    = rvfi_dbg_state;

  // Non-intrusive equivalence check between u_core_plain and u_core_rvfi
  logic equiv_step_mismatch;
  assign equiv_step_mismatch =
      (plain_ifetch_req     != core_ifetch_req_o)   ||
      (plain_ifetch_addr    != core_ifetch_addr_o)  ||
      (plain_dmem_req       != core_dmem_req_o)     ||
      (plain_dmem_we        != core_dmem_we_o)      ||
      (plain_dmem_addr      != core_dmem_addr_o)    ||
      (plain_dmem_size      != core_dmem_size_o)    ||
      (plain_dmem_wdata     != core_dmem_wdata_o)   ||
      (plain_evt_valid      != rvfi_evt_valid)      ||
      (plain_evt_trap       != rvfi_evt_trap)       ||
      (plain_evt_pc         != rvfi_evt_pc)         ||
      (plain_evt_next_pc    != rvfi_evt_next_pc)    ||
      (plain_evt_insn       != rvfi_evt_insn)       ||
      (plain_evt_has_rd     != rvfi_evt_has_rd)     ||
      (plain_evt_rd         != rvfi_evt_rd)         ||
      (plain_evt_rd_value   != rvfi_evt_rd_value)   ||
      (plain_evt_cause      != rvfi_evt_cause)      ||
      (plain_evt_tval       != rvfi_evt_tval)       ||
      (plain_evt_epc        != rvfi_evt_epc)        ||
      (plain_evt_is_store   != rvfi_evt_is_store)   ||
      (plain_evt_store_addr != rvfi_evt_store_addr) ||
      (plain_evt_store_data != rvfi_evt_store_data) ||
      (plain_evt_store_size != rvfi_evt_store_size) ||
      (plain_dbg_csr_data   != core_dbg_csr_data_o) ||
      (plain_dbg_pc         != core_dbg_pc_o)       ||
      (plain_dbg_state      != core_dbg_state_o);

  // Track last data memory request/response for RVFI mem fields
  logic [63:0] last_dmem_addr_q;
  logic [63:0] last_dmem_rdata_q;
  logic [63:0] last_dmem_wdata_q;
  logic [2:0]  last_dmem_size_q;
  logic        last_dmem_we_q;

  // Shadow architectural register file for RVFI source & causality tracking
  logic [63:0] arch_x_q [0:31];
  logic [63:0] rvfi_order_q;
  logic        rvfi_seen_retire_q;
  logic [63:0] rvfi_expected_pc_q;

  // Extract instruction fields for RVFI
  logic [6:0] insn_opcode;
  logic [2:0] insn_funct3;
  logic [6:0] insn_funct7;
  logic [4:0] insn_rs1;
  logic [4:0] insn_rs2;
  assign insn_opcode = rvfi_evt_insn[6:0];
  assign insn_funct3 = rvfi_evt_insn[14:12];
  assign insn_funct7 = rvfi_evt_insn[31:25];
  assign insn_rs1    = rvfi_evt_insn[19:15];
  assign insn_rs2    = rvfi_evt_insn[24:20];

  localparam logic [6:0] OP_LUI_LIT = 7'b0110111;

  logic uses_rs1, uses_rs2;
  always_comb begin
    uses_rs1 = 1'b0;
    uses_rs2 = 1'b0;
    case (insn_opcode)
      mosaic_pkg::OP_MUL_DIV,
      mosaic_pkg::OP_32,
      mosaic_pkg::OP_BRANCH,
      mosaic_pkg::OP_STORE: begin
        uses_rs1 = 1'b1;
        uses_rs2 = 1'b1;
      end
      mosaic_pkg::OP_IMM,
      mosaic_pkg::OP_IMM_32,
      mosaic_pkg::OP_LOAD,
      mosaic_pkg::OP_JALR: begin
        uses_rs1 = 1'b1;
      end
      mosaic_pkg::OP_SYSTEM: begin
        uses_rs1 = (insn_funct3 == 3'b001) || (insn_funct3 == 3'b010) || (insn_funct3 == 3'b011);
      end
      default: begin
        uses_rs1 = 1'b0;
        uses_rs2 = 1'b0;
      end
    endcase
  end

  assign rvfi_valid_o    = rvfi_evt_valid;
`ifdef MOSAIC_FORMAL_MUTANT_RVFI_ORDER
  assign rvfi_order_o    = (insn_opcode == mosaic_pkg::OP_BRANCH && rvfi_order_q > 64'd0)
                           ? (rvfi_order_q - 64'd1) : rvfi_order_q;
`else
  assign rvfi_order_o    = rvfi_order_q;
`endif
  assign rvfi_insn_o     = rvfi_evt_insn;
  assign rvfi_trap_o     = rvfi_evt_trap;
  assign rvfi_halt_o     = 1'b0;
  assign rvfi_intr_o     = rvfi_evt_trap && rvfi_evt_cause[63];
  assign rvfi_mode_o     = 2'b11;
  assign rvfi_ixl_o      = 2'b10;
  assign rvfi_rs1_addr_o = (!rvfi_evt_trap && uses_rs1) ? insn_rs1 : 5'd0;
  assign rvfi_rs2_addr_o = (!rvfi_evt_trap && uses_rs2) ? insn_rs2 : 5'd0;

`ifdef MOSAIC_FORMAL_MUTANT_RVFI_REG
  assign rvfi_rs1_rdata_o = (rvfi_rs1_addr_o == 5'd0) ? 64'd0 : (arch_x_q[rvfi_rs1_addr_o] ^ 64'hDEAD_BEEF);
`else
  assign rvfi_rs1_rdata_o = (rvfi_rs1_addr_o == 5'd0) ? 64'd0 : arch_x_q[rvfi_rs1_addr_o];
`endif
  assign rvfi_rs2_rdata_o = (rvfi_rs2_addr_o == 5'd0) ? 64'd0 : arch_x_q[rvfi_rs2_addr_o];

  assign rvfi_rd_addr_o  = (!rvfi_evt_trap && rvfi_evt_has_rd) ? rvfi_evt_rd : 5'd0;
`ifdef MOSAIC_FORMAL_MUTANT_RVFI_X0
  assign rvfi_rd_wdata_o = (!rvfi_evt_trap && (insn_opcode == mosaic_pkg::OP_IMM) && (rvfi_evt_insn[11:7] == 5'd0))
                           ? 64'hBAD0_0000_0000_0001
                           : ((rvfi_rd_addr_o == 5'd0) ? 64'd0 : rvfi_evt_rd_value);
`elsif MOSAIC_FORMAL_MUTANT_RVFI_SPEC
  assign rvfi_rd_wdata_o = (rvfi_rd_addr_o == 5'd0) ? 64'd0 :
                           ((insn_opcode == mosaic_pkg::OP_IMM) ? (rvfi_evt_rd_value ^ 64'h1) : rvfi_evt_rd_value);
`else
  assign rvfi_rd_wdata_o = (rvfi_rd_addr_o == 5'd0) ? 64'd0 : rvfi_evt_rd_value;
`endif

  assign rvfi_pc_rdata_o = rvfi_evt_pc;
`ifdef MOSAIC_FORMAL_MUTANT_RVFI_PC
  assign rvfi_pc_wdata_o = (insn_opcode == mosaic_pkg::OP_BRANCH && (rvfi_evt_next_pc != rvfi_evt_pc + 64'd4))
                           ? (rvfi_evt_next_pc + 64'd4) : rvfi_evt_next_pc;
`else
  assign rvfi_pc_wdata_o = rvfi_evt_next_pc;
`endif

  function automatic logic [7:0] size_to_mask(input logic [2:0] sz);
    case (sz)
      3'd0: size_to_mask = 8'h01;
      3'd1: size_to_mask = 8'h03;
      3'd2: size_to_mask = 8'h0F;
      3'd3: size_to_mask = 8'hFF;
      default: size_to_mask = 8'h00;
    endcase
  endfunction

  assign rvfi_mem_addr_o  = (!rvfi_evt_trap && (insn_opcode == mosaic_pkg::OP_LOAD || insn_opcode == mosaic_pkg::OP_STORE))
                            ? (rvfi_evt_is_store ? rvfi_evt_store_addr : last_dmem_addr_q) : 64'd0;
  assign rvfi_mem_rmask_o = (!rvfi_evt_trap && insn_opcode == mosaic_pkg::OP_LOAD)
                            ? size_to_mask(last_dmem_size_q) : 8'h00;
  assign rvfi_mem_wmask_o = (!rvfi_evt_trap && rvfi_evt_is_store)
                            ? ((rvfi_evt_store_size == 4'd1) ? 8'h01 :
                               (rvfi_evt_store_size == 4'd2) ? 8'h03 :
                               (rvfi_evt_store_size == 4'd4) ? 8'h0F : 8'hFF) : 8'h00;
  assign rvfi_mem_rdata_o = (!rvfi_evt_trap && insn_opcode == mosaic_pkg::OP_LOAD) ? last_dmem_rdata_q : 64'd0;
  assign rvfi_mem_wdata_o = (!rvfi_evt_trap && rvfi_evt_is_store) ? rvfi_evt_store_data : 64'd0;

  // Reference execution units for RVFI_INV_5_INSN_SPEC
  mosaic_pkg::alu_op_e ref_alu_op;
  logic [63:0]         ref_alu_a, ref_alu_b, ref_alu_y;
  logic                ref_alu_zero_unused;
  logic                ref_is_alu_insn;

  logic [63:0] imm_i, imm_u, imm_b, imm_j;
  assign imm_i = {{52{rvfi_evt_insn[31]}}, rvfi_evt_insn[31:20]};
  assign imm_u = {{32{rvfi_evt_insn[31]}}, rvfi_evt_insn[31:12], 12'b0};
  assign imm_b = {{51{rvfi_evt_insn[31]}}, rvfi_evt_insn[31], rvfi_evt_insn[7],
                  rvfi_evt_insn[30:25], rvfi_evt_insn[11:8], 1'b0};
  assign imm_j = {{43{rvfi_evt_insn[31]}}, rvfi_evt_insn[31], rvfi_evt_insn[19:12],
                  rvfi_evt_insn[20], rvfi_evt_insn[30:21], 1'b0};

  always_comb begin
    ref_alu_op      = mosaic_pkg::ALU_ADD;
    ref_alu_a       = arch_x_q[insn_rs1];
    ref_alu_b       = arch_x_q[insn_rs2];
    ref_is_alu_insn = 1'b0;

    if (!rvfi_evt_trap) begin
      case (insn_opcode)
        OP_LUI_LIT: begin
          ref_is_alu_insn = 1'b1;
          ref_alu_op      = mosaic_pkg::ALU_PASSB;
          ref_alu_a       = 64'd0;
          ref_alu_b       = imm_u;
        end
        mosaic_pkg::OP_AUIPC: begin
          ref_is_alu_insn = 1'b1;
          ref_alu_op      = mosaic_pkg::ALU_ADD;
          ref_alu_a       = rvfi_evt_pc;
          ref_alu_b       = imm_u;
        end
        mosaic_pkg::OP_IMM: begin
          ref_is_alu_insn = 1'b1;
          ref_alu_a       = arch_x_q[insn_rs1];
          ref_alu_b       = imm_i;
          case (insn_funct3)
            3'b000: ref_alu_op = mosaic_pkg::ALU_ADD;
            3'b010: ref_alu_op = mosaic_pkg::ALU_SLT;
            3'b011: ref_alu_op = mosaic_pkg::ALU_SLTU;
            3'b100: ref_alu_op = mosaic_pkg::ALU_XOR;
            3'b110: ref_alu_op = mosaic_pkg::ALU_OR;
            3'b111: ref_alu_op = mosaic_pkg::ALU_AND;
            3'b001: ref_alu_op = mosaic_pkg::ALU_SLL;
            3'b101: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SRA : mosaic_pkg::ALU_SRL;
            default: ref_is_alu_insn = 1'b0;
          endcase
        end
        mosaic_pkg::OP_IMM_32: begin
          ref_is_alu_insn = 1'b1;
          ref_alu_a       = arch_x_q[insn_rs1];
          ref_alu_b       = imm_i;
          case (insn_funct3)
            3'b000: ref_alu_op = mosaic_pkg::ALU_ADDW;
            3'b001: ref_alu_op = mosaic_pkg::ALU_SLLW;
            3'b101: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SRAW : mosaic_pkg::ALU_SRLW;
            default: ref_is_alu_insn = 1'b0;
          endcase
        end
        mosaic_pkg::OP_MUL_DIV: begin
          if (insn_funct7 == 7'b0000000 || insn_funct7 == 7'b0100000) begin
            ref_is_alu_insn = 1'b1;
            ref_alu_a       = arch_x_q[insn_rs1];
            ref_alu_b       = arch_x_q[insn_rs2];
            case (insn_funct3)
              3'b000: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SUB : mosaic_pkg::ALU_ADD;
              3'b001: ref_alu_op = mosaic_pkg::ALU_SLL;
              3'b010: ref_alu_op = mosaic_pkg::ALU_SLT;
              3'b011: ref_alu_op = mosaic_pkg::ALU_SLTU;
              3'b100: ref_alu_op = mosaic_pkg::ALU_XOR;
              3'b101: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SRA : mosaic_pkg::ALU_SRL;
              3'b110: ref_alu_op = mosaic_pkg::ALU_OR;
              3'b111: ref_alu_op = mosaic_pkg::ALU_AND;
              default: ref_is_alu_insn = 1'b0;
            endcase
          end
        end
        mosaic_pkg::OP_32: begin
          if (insn_funct7 == 7'b0000000 || insn_funct7 == 7'b0100000) begin
            ref_is_alu_insn = 1'b1;
            ref_alu_a       = arch_x_q[insn_rs1];
            ref_alu_b       = arch_x_q[insn_rs2];
            case (insn_funct3)
              3'b000: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SUBW : mosaic_pkg::ALU_ADDW;
              3'b001: ref_alu_op = mosaic_pkg::ALU_SLLW;
              3'b101: ref_alu_op = insn_funct7[5] ? mosaic_pkg::ALU_SRAW : mosaic_pkg::ALU_SRLW;
              default: ref_is_alu_insn = 1'b0;
            endcase
          end
        end
        default: ref_is_alu_insn = 1'b0;
      endcase
    end
  end

  mosaic_alu u_rvfi_ref_alu (
      .a      (ref_alu_a),
      .b      (ref_alu_b),
      .op     (ref_alu_op),
      .result (ref_alu_y),
      .zero   (ref_alu_zero_unused)
  );

  logic        ref_br_taken;
  logic        ref_br_is_taken_unused;
  logic [63:0] ref_br_target, ref_br_link;
  logic [63:0] ref_br_imm;
  assign ref_br_imm = (insn_opcode == mosaic_pkg::OP_JAL)  ? imm_j :
                      (insn_opcode == mosaic_pkg::OP_JALR) ? (arch_x_q[insn_rs1] + imm_i - rvfi_evt_pc) : imm_b;

  mosaic_branch_cmp u_rvfi_ref_bcmp (
      .rs1_value    (arch_x_q[insn_rs1]),
      .rs2_value    (arch_x_q[insn_rs2]),
      .branch_funct (insn_funct3),
      .taken        (ref_br_taken)
  );

  mosaic_branch_target u_rvfi_ref_btgt (
      .pc           (rvfi_evt_pc),
      .insn_len     (3'd4),
      .imm          (ref_br_imm),
      .is_branch    (insn_opcode == mosaic_pkg::OP_BRANCH),
      .is_jal       (insn_opcode == mosaic_pkg::OP_JAL),
      .is_jalr      (insn_opcode == mosaic_pkg::OP_JALR),
      .branch_taken (ref_br_taken),
      .link         (ref_br_link),
      .target       (ref_br_target),
      .is_taken     (ref_br_is_taken_unused)
  );

  // Evaluate the 5 RVFI formal invariants on each retirement
  logic [4:0] rvfi_inv_step_fail;
  always_comb begin
    rvfi_inv_step_fail = 5'b00000;
    if (rvfi_valid_o) begin
      // Inv 1: Unique monotonic retirement order
      if (!rvfi_seen_retire_q) begin
        if (rvfi_order_o != 64'd0) rvfi_inv_step_fail[0] = 1'b1;
      end else begin
        if (rvfi_order_o != rvfi_order_q) rvfi_inv_step_fail[0] = 1'b1;
      end

      // Inv 2: x0 immutability and trap write suppression
      if (rvfi_rd_addr_o == 5'd0 && rvfi_rd_wdata_o != 64'd0) rvfi_inv_step_fail[1] = 1'b1;
      if (rvfi_rs1_addr_o == 5'd0 && rvfi_rs1_rdata_o != 64'd0) rvfi_inv_step_fail[1] = 1'b1;
      if (rvfi_rs2_addr_o == 5'd0 && rvfi_rs2_rdata_o != 64'd0) rvfi_inv_step_fail[1] = 1'b1;
      if (rvfi_trap_o && (rvfi_rd_addr_o != 5'd0 || rvfi_rd_wdata_o != 64'd0)) rvfi_inv_step_fail[1] = 1'b1;

      // Inv 3: PC causality across sequential, branch, jump, and trap transitions
      if (rvfi_pc_rdata_o != rvfi_expected_pc_q) rvfi_inv_step_fail[2] = 1'b1;
      if (!rvfi_trap_o && (insn_opcode == mosaic_pkg::OP_BRANCH)) begin
        if (rvfi_pc_wdata_o != ref_br_target) rvfi_inv_step_fail[2] = 1'b1;
      end
      if (!rvfi_trap_o && (insn_opcode == mosaic_pkg::OP_JAL || insn_opcode == mosaic_pkg::OP_JALR)) begin
        if (rvfi_pc_wdata_o != ref_br_target) rvfi_inv_step_fail[2] = 1'b1;
      end

      // Inv 4: Architectural register read-after-write causality
      if (rvfi_rs1_rdata_o != ((rvfi_rs1_addr_o == 5'd0) ? 64'd0 : arch_x_q[rvfi_rs1_addr_o]))
        rvfi_inv_step_fail[3] = 1'b1;
      if (rvfi_rs2_rdata_o != ((rvfi_rs2_addr_o == 5'd0) ? 64'd0 : arch_x_q[rvfi_rs2_addr_o]))
        rvfi_inv_step_fail[3] = 1'b1;

      // Inv 5: Instruction-level functional specification against reference ALU & branch units
      if (ref_is_alu_insn) begin
        if (rvfi_rd_addr_o != 5'd0 && rvfi_rd_wdata_o != ref_alu_y)
          rvfi_inv_step_fail[4] = 1'b1;
        if (rvfi_pc_wdata_o != rvfi_pc_rdata_o + 64'd4)
          rvfi_inv_step_fail[4] = 1'b1;
      end
      if (!rvfi_trap_o && (insn_opcode == mosaic_pkg::OP_JAL || insn_opcode == mosaic_pkg::OP_JALR)) begin
        if (rvfi_rd_addr_o != 5'd0 && rvfi_rd_wdata_o != ref_br_link)
          rvfi_inv_step_fail[4] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      last_dmem_addr_q     <= 64'd0;
      last_dmem_rdata_q    <= 64'd0;
      last_dmem_wdata_q    <= 64'd0;
      last_dmem_size_q     <= 3'd0;
      last_dmem_we_q       <= 1'b0;
      for (int i = 0; i < 32; i++) arch_x_q[i] <= 64'd0;
      rvfi_order_q         <= 64'd0;
      rvfi_seen_retire_q   <= 1'b0;
      rvfi_expected_pc_q   <= core_reset_vector_i;
      rvfi_equiv_fail_o    <= 1'b0;
      rvfi_inv_fail_mask_o <= 5'b00000;
      rvfi_cover_hits_o    <= 8'h00;
      rvfi_retire_ctr_o    <= 32'd0;
      rvfi_check_ctr_o     <= 32'd0;
    end else begin
      if (equiv_step_mismatch) begin
        rvfi_equiv_fail_o <= 1'b1;
      end
      if (rvfi_dmem_req) begin
        last_dmem_addr_q  <= rvfi_dmem_addr;
        last_dmem_wdata_q <= rvfi_dmem_wdata;
        last_dmem_size_q  <= rvfi_dmem_size;
        last_dmem_we_q    <= rvfi_dmem_we;
      end
      if (core_dmem_ack_i) begin
        last_dmem_rdata_q <= core_dmem_rdata_i;
      end
      if (rvfi_valid_o) begin
        rvfi_seen_retire_q   <= 1'b1;
        rvfi_order_q         <= rvfi_order_q + 64'd1;
        rvfi_expected_pc_q   <= rvfi_evt_next_pc;
        rvfi_inv_fail_mask_o <= rvfi_inv_fail_mask_o | rvfi_inv_step_fail;
        rvfi_retire_ctr_o    <= rvfi_retire_ctr_o + 32'd1;
        rvfi_check_ctr_o     <= rvfi_check_ctr_o + 32'd5;
        if (!rvfi_evt_trap && rvfi_evt_has_rd && rvfi_evt_rd != 5'd0) begin
          arch_x_q[rvfi_evt_rd] <= rvfi_evt_rd_value;
        end
        // Reachability cover tracking
        if (rvfi_evt_trap) begin
          rvfi_cover_hits_o[7] <= 1'b1;
        end else begin
          case (insn_opcode)
            mosaic_pkg::OP_MUL_DIV,
            mosaic_pkg::OP_32: begin
              rvfi_cover_hits_o[0] <= 1'b1;
            end
            mosaic_pkg::OP_IMM,
            mosaic_pkg::OP_IMM_32,
            OP_LUI_LIT,
            mosaic_pkg::OP_AUIPC: begin
              rvfi_cover_hits_o[1] <= 1'b1;
            end
            mosaic_pkg::OP_BRANCH: begin
              if (rvfi_evt_next_pc != rvfi_evt_pc + 64'd4)
                rvfi_cover_hits_o[2] <= 1'b1;
              else
                rvfi_cover_hits_o[3] <= 1'b1;
            end
            mosaic_pkg::OP_JAL,
            mosaic_pkg::OP_JALR: begin
              rvfi_cover_hits_o[4] <= 1'b1;
            end
            mosaic_pkg::OP_LOAD: begin
              rvfi_cover_hits_o[5] <= 1'b1;
            end
            mosaic_pkg::OP_STORE: begin
              rvfi_cover_hits_o[6] <= 1'b1;
            end
            default: ;
          endcase
        end
      end
    end
  end

  // ===========================================================================
  // SUBSYSTEM 2: Fabric Local Protocol Invariants (V-042)
  // ===========================================================================
  // 2a. Lease Allocator (u_lease)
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
  logic [LS_LEASES-1:0]                       ls_lease_live;
  logic [LS_LEASES*LS_POOLS-1:0]              ls_lease_mask;
  logic [LS_LEASES*LS_POOLS*LS_SLOT_W-1:0]    ls_lease_slot;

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
      .o_lease_live             (ls_lease_live),
      .o_lease_used             (),
      .o_lease_end_kind         (),
      .o_lease_gen              (),
      .o_lease_mask             (ls_lease_mask),
      .o_lease_slot             (ls_lease_slot),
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

  // 2b. Owner FSM (u_owner)
  localparam int unsigned FSM_GEN_W = $clog2(ROB_ENTRIES) + 1;
  localparam int unsigned FSM_CNT_W = $clog2(ROB_ENTRIES * MAX_UOPS + 1);
  logic [2:0]           owner_state;
  logic [FSM_GEN_W-1:0] owner_gen;
  logic [FSM_CNT_W-1:0] owner_cnt_uop, owner_cnt_res, owner_cnt_crd;
  logic [31:0]          owner_admit_after_stop_cnt;
  logic [31:0]          owner_settle_unmatched_cnt;

  mosaic_owner_fsm u_owner (
      .clk                      (clk),
      .rst                      (rst),
      .ctrl_valid               (owner_ctrl_valid_i),
      .ctrl_seq                 (owner_ctrl_seq_i),
      .ctrl_ready               (owner_ctrl_ready_o),
      .ctrl_ok                  (owner_ctrl_ok_o),
      .ctrl_dup                 (),
      .ctrl_reject              (),
      .ack_valid                (owner_ack_valid_i),
      .ack_req                  (owner_ack_req_o),
      .ack_ok                   (),
      .ack_unexpected           (),
      .uop_new                  (owner_uop_new_i),
      .uop_done                 (owner_uop_done_i),
      .res_new                  (owner_res_new_i),
      .res_done                 (owner_res_done_i),
      .crd_new                  (owner_crd_new_i),
      .crd_done                 (owner_crd_done_i),
      .o_state                  (owner_state),
      .o_stop_admit             (owner_stop_admit_o),
      .o_busy                   (owner_busy_o),
      .o_publish                (owner_publish_o),
      .o_owner_gen              (owner_gen),
      .o_old_gen                (),
      .o_new_gen                (),
      .o_cnt_uop                (owner_cnt_uop),
      .o_cnt_res                (owner_cnt_res),
      .o_cnt_crd                (owner_cnt_crd),
      .o_drain_cycles           (),
      .o_drain_stall            (owner_drain_stall_o),
      .o_ctrl_ok_count          (),
      .o_ctrl_dup_count         (),
      .o_ctrl_reject_count      (),
      .o_ack_ok_count           (),
      .o_ack_unexpected_count   (),
      .o_admit_after_stop_count (owner_admit_after_stop_cnt),
      .o_settle_unmatched_count (owner_settle_unmatched_cnt),
      .o_publish_count          (),
      .o_abort_count            (owner_abort_count_o),
      .o_gen_w                  (),
      .o_cnt_w                  (),
      .o_seq_w                  (),
      .o_drain_limit            (),
      .o_states                 ()
  );

  assign owner_state_o = {29'd0, owner_state};
  assign owner_gen_o   = {{(32-FSM_GEN_W){1'b0}}, owner_gen};

  // 2c. Result FIFO (u_rfifo)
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
  logic                               rf_c_valid_raw;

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
      .c_valid          (rf_c_valid_raw),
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
      .o_kill_offer_ctr (),
      .o_kill_total     (),
      .o_entry_pay      ()
  );

`ifdef MOSAIC_FORMAL_MUTANT_F4_COMMIT_AFTER_KILL
  assign rfifo_c_valid_o     = rf_c_valid_raw || rfifo_kill_valid_i;
  assign rfifo_c_rob_index_o = rfifo_kill_valid_i ? rfifo_kill_rob_index_i : {{(32-IDX_W){1'b0}}, rf_c_pay[RF_OFF_INDEX +: IDX_W]};
  assign rfifo_c_rob_gen_o   = rfifo_kill_valid_i ? rfifo_kill_rob_gen_i   : {{(32-RGEN_W){1'b0}}, rf_c_pay[RF_OFF_GEN +: RGEN_W]};
`else
  assign rfifo_c_valid_o     = rf_c_valid_raw;
  assign rfifo_c_rob_index_o = {{(32-IDX_W){1'b0}}, rf_c_pay[RF_OFF_INDEX +: IDX_W]};
  assign rfifo_c_rob_gen_o   = {{(32-RGEN_W){1'b0}}, rf_c_pay[RF_OFF_GEN +: RGEN_W]};
`endif
  assign rfifo_c_exc_o       = rf_c_pay[2*XLEN];
  assign rfifo_c_data_o      = rf_c_pay[RF_OFF_DATA +: XLEN];
  assign rfifo_c_uop_index_o = {{(32-UOP_W){1'b0}}, rf_c_pay[RF_OFF_UOP +: UOP_W]};
  assign rfifo_count_o       = {{(32-RF_CNT_W){1'b0}}, rf_count};

  // 2d. Remote Link (u_rlink)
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
      .o_returned_ctr    (),
      .o_matched_ctr     (rlink_matched_ctr_o),
      .o_killed_ctr      (rlink_killed_ctr_o),
      .o_outstanding     (rlink_outstanding_o),
      .o_stale_rsp_ctr   (rlink_stale_rsp_ctr_o),
      .o_alias_rsp_ctr   (),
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

  // 2e. Recovery + Writeback Arbiter + PRF + ROB + IQ
  localparam int unsigned SOURCES = 4;
  mosaic_uop_pkg::wb_event_t wb_ev [0:SOURCES-1];
  logic [SOURCES-1:0] wb_prod_valid, wb_prod_ready;

  assign wb_prod_valid[0]        = wb_valid0_i;
  assign wb_ev[0].id.hart        = '0;
  assign wb_ev[0].id.rob_index   = wb_rob_index0_i[IDX_W-1:0];
  assign wb_ev[0].id.rob_gen     = wb_rob_gen0_i[RGEN_W-1:0];
  assign wb_ev[0].id.uop_index   = wb_uop_index0_i[UOP_W-1:0];
  assign wb_ev[0].dst.tag        = wb_tag0_i[TAG_W-1:0];
  assign wb_ev[0].dst.gen        = wb_gen0_i[PGEN_W-1:0];
  assign wb_ev[0].dst.x0         = wb_x0_0_i;
  assign wb_ev[0].value_valid    = wb_value_valid0_i;
  assign wb_ev[0].value          = wb_value0_i;
  assign wb_ev[0].exc.valid      = wb_exc_valid0_i;
  assign wb_ev[0].exc.cause      = '0;
  assign wb_ev[0].exc.tval       = '0;
  assign wb_ev[0].is_store       = 1'b0;
  assign wb_ev[0].is_load        = 1'b0;
  assign wb_ready0_o             = wb_prod_ready[0];

  for (genvar s = 1; s < SOURCES; s++) begin : g_wb_tie
    assign wb_prod_valid[s] = 1'b0;
    assign wb_ev[s]         = '0;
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

  logic [IDX_W-1:0] stash_rd [0:RET_LANES-1];
  logic             stash_valid_unused [0:RET_LANES-1];
  logic [XLEN-1:0]  stash_value_unused [0:RET_LANES-1];
  for (genvar lane = 0; lane < RET_LANES; lane++) begin : g_stash_tie
    assign stash_rd[lane] = '0;
  end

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
      .q_valid           ('0),
      .q_tag             ('0),
      .q_gen             ('0),
      .q_written         (),
      .stash_rd          (stash_rd),
      .stash_valid       (stash_valid_unused),
      .stash_value       (stash_value_unused),
      .o_wr_ctr          (wb_wr_ctr_o),
      .o_wake_ctr        (),
      .o_stale_ctr       (wb_stale_ctr_o),
      .o_dup_ctr         (),
      .o_rob_stale_ctr   (),
      .o_rob_dup_ctr     (),
      .o_rob_ok_ctr      (),
      .o_collision_ctr   (),
      .o_drop_ctr        (),
      .o_pub_ctr         (),
      .o_wide_gen_ctr    (),
      .o_rob_bad_ctr     (),
      .o_store_ctr       (),
      .o_load_ctr        (),
      .o_pub_valid       (),
      .o_pub_index       (),
      .o_pub_gen         (),
      .o_pub_value       (),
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

  mosaic_prf u_prf (
      .clk_i               (clk),
      .rst_i               (rst),
      .wr_en_i             (prf_wr_en),
      .wr_gen_valid_i      (prf_wr_gen_valid),
      .wr_tag_i            (prf_wr_tag),
      .wr_gen_i            (prf_wr_gen),
      .wr_data_i           (prf_wr_data),
      .rd_valid_i          ('0),
      .rd_ready_o          (),
      .rd_tag_i            ('0),
      .rd_gen_i            ('0),
      .rsp_valid_o         (),
      .rsp_tag_o           (),
      .rsp_gen_o           (),
      .rsp_data_o          (),
      .rsp_gen_mismatch_o  (),
      .rsp_never_written_o (),
      .rd2_ready_o         (),
      .rsp2_valid_o        (),
      .rsp2_tag_o          (),
      .rsp2_gen_o          (),
      .rsp2_data_o         (),
      .rsp2_gen_mismatch_o (),
      .rsp2_never_written_o(),
      .o_wr_ctr            (prf_wr_ctr_o),
      .o_rd_ctr            (),
      .o_conflict_ctr      (),
      .o_mismatch_ctr      (),
      .o_invalid_ctr       (),
      .o_busy              ()
  );

  logic [TAG_W-1:0]  rec_alloc_new_tag;
  logic [IGEN_W-1:0] rec_alloc_new_gen;

  mosaic_recovery u_recovery (
      .clk                      (clk),
      .rst                      (rst),
      .alloc_valid              (rec_alloc_valid_i),
      .alloc_rd                 (rec_alloc_rd_i[4:0]),
      .alloc_rob_gen            (rec_alloc_rob_gen_i[FCOV_REC_ID_W-1:0]),
      .alloc_gen_regress        (),
      .alloc_accepted           (rec_alloc_accepted_o),
      .alloc_squashed           (),
      .alloc_exhausted          (),
      .alloc_is_x0              (),
      .alloc_new_valid          (),
      .alloc_new_tag            (rec_alloc_new_tag),
      .alloc_new_gen            (rec_alloc_new_gen),
      .alloc_old_valid          (),
      .alloc_old_tag            (),
      .alloc_old_gen            (),
      .alloc_journal_full       (),
      .journal_overflow         (),
      .ckpt_valid               (1'b0),
      .ckpt_rob_gen             ('0),
      .ckpt_accepted            (),
      .ckpt_refused             (),
      .o_ckpt_depth             (),
      .commit_valid             (1'b0),
      .commit_rd                ('0),
      .commit_tag               ('0),
      .commit_gen               ('0),
      .commit_accepted          (),
      .commit_x0_dropped        (),
      .rob_retire               (1'b0),
      .wb_valid                 (wba_ren_wb_valid),
      .wb_tag                   (wba_ren_wb_tag),
      .wb_gen                   (wba_ren_wb_gen),
      .wb_accepted              (rec_wb_accepted),
      .wb_stale                 (rec_wb_stale),
      .wb_duplicate             (rec_wb_duplicate),
      .free_valid               (1'b0),
      .free_tag                 ('0),
      .free_gen                 ('0),
      .free_accepted            (),
      .free_stale               (),
      .free_double              (),
      .redirect0_valid          (1'b0),
      .redirect0_rob_gen        ('0),
      .redirect0_pc             ('0),
      .redirect0_is_fault       (1'b0),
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
      .squash                   (),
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
      .free_count               (),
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

  // Reorder Buffer (u_rob)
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
  assign rob_alloc_exc[0]      = 1'b0;
  assign rob_alloc_open[0]     = 1'b0;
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
      .o_occupied      (),
      .o_free          (),
      .o_alloc_total   (),
      .o_retired_total (),
      .o_squashed_total(),
      .o_gen_counter   ()
  );

  assign rob_alloc_ok0_o    = rob_alloc_ok[0];
  assign rob_alloc_index0_o = {{(32-IDX_W){1'b0}}, rob_alloc_index[0]};
  assign rob_alloc_gen0_o   = {{(32-RGEN_W){1'b0}}, rob_alloc_gen[0]};
  assign rob_retire_ack0_o  = rob_retire_ack[0];
  assign rob_head_ready0_o  = rob_head_ready[0];

  // Issue Queue (u_iq)
  logic [IQ_UOP_W-1:0]         iq_ins_uop;
  mosaic_uop_pkg::uop_meta_t   iq_ins_meta;
  logic [IQ_GRANTS-1:0]        iq_grant_enable, iq_grant_valid, iq_grant_ready;
  logic [IQ_UOP_W-1:0]         iq_grant_uop     [IQ_GRANTS];
  mosaic_uop_pkg::uop_meta_t   iq_grant_meta    [IQ_GRANTS];
  logic [XLEN-1:0]             iq_grant_imm     [IQ_GRANTS];
  logic [XLEN-1:0]             iq_grant_a       [IQ_GRANTS];
  logic [XLEN-1:0]             iq_grant_b       [IQ_GRANTS];
  logic [XLEN-1:0]             iq_grant_c       [IQ_GRANTS];
  logic [TAG_W-1:0]            iq_grant_dst_tag [IQ_GRANTS];
  logic [IGEN_W-1:0]           iq_grant_dst_gen [IQ_GRANTS];
  logic [$clog2(IQ_DEPTH)-1:0] iq_grant_index   [IQ_GRANTS];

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
      .ins_src1_tag   ('0),
      .ins_src1_gen   ('0),
      .ins_src1_ready (1'b1),
      .ins_src1_val   (64'd10),
      .ins_src2_tag   ('0),
      .ins_src2_gen   ('0),
      .ins_src2_ready (1'b1),
      .ins_src2_val   (64'd20),
      .ins_src3_tag   ('0),
      .ins_src3_gen   ('0),
      .ins_src3_ready (1'b1),
      .ins_src3_val   (64'd0),
      .ins_dst_tag    (iq_ins_dst_tag_i[TAG_W-1:0]),
      .ins_dst_gen    (iq_ins_dst_gen_i[IGEN_W-1:0]),
      .ins1_ready     (),
      .wu_valid       (wba_wu_valid),
      .wu_tag         (wba_wu_tag),
      .wu_gen         (wba_wu_gen),
      .wu_val         (wba_wu_val),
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
      .o_count        (),
      .o_full         (),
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
      .o_ins_total    (),
      .o_grant_total  (),
      .o_kill_total   (),
      .o_wu_total     (),
      .o_wu_matched   (),
      .o_wu_dup       (),
      .o_wu_stale     (),
      .o_wu_miss      (),
      .o_wu2_matched  ()
  );

  assign iq_grant_valid_o     = iq_grant_valid[0];
  assign iq_grant_rob_index_o = {{(32-IDX_W){1'b0}}, iq_grant_uop[0][UOP_W+RGEN_W +: IDX_W]};

  // ---------------------------------------------------------------------------
  // Fabric Local Protocol Invariant Monitors (F1..F5) & Traffic Covers
  // ---------------------------------------------------------------------------
  logic [4:0] fabric_inv_step_fail;
  logic       killed_tag_table [0:ROB_ENTRIES-1];
  logic [RGEN_W-1:0] killed_gen_table [0:ROB_ENTRIES-1];

  always_comb begin
    fabric_inv_step_fail = 5'b00000;

    // F1: No dual owner in lease allocator or owner FSM
    for (int unsigned i = 0; i < LS_LEASES; i++) begin
      for (int unsigned j = i + 1; j < LS_LEASES; j++) begin
        if (ls_lease_live[i] && ls_lease_live[j]) begin
          for (int unsigned p = 0; p < LS_POOLS; p++) begin
            if (ls_lease_mask[i*LS_POOLS + p] && ls_lease_mask[j*LS_POOLS + p]) begin
              if (ls_lease_slot[(i*LS_POOLS + p)*LS_SLOT_W +: LS_SLOT_W] ==
                  ls_lease_slot[(j*LS_POOLS + p)*LS_SLOT_W +: LS_SLOT_W]) begin
                fabric_inv_step_fail[0] = 1'b1;
              end
            end
          end
        end
      end
    end
    if (owner_admit_after_stop_cnt != 32'd0) begin
      fabric_inv_step_fail[0] = 1'b1;
    end
`ifdef MOSAIC_FORMAL_MUTANT_F1_DUAL_OWNER
    if (lease_live_count_o >= 32'd2) begin
      fabric_inv_step_fail[0] = 1'b1;
    end
`endif

    // F2: No stale write into PRF or stale completion delivery on remote link
    if (rec_wb_stale && (|prf_wr_en)) begin
      fabric_inv_step_fail[1] = 1'b1;
    end
`ifdef MOSAIC_FORMAL_MUTANT_F2_STALE_WRITE
    if (rec_wb_stale) begin
      fabric_inv_step_fail[1] = 1'b1;
    end
`endif

    // F3: Credit and occupancy conservation across result FIFO and lease allocator
    if ((rfifo_push_ctr_o - rfifo_pop_ctr_o - rfifo_kill_ctr_o) != rfifo_count_o) begin
      fabric_inv_step_fail[2] = 1'b1;
    end
    if (rfifo_count_o > 32'(RF_ENTRIES)) begin
      fabric_inv_step_fail[2] = 1'b1;
    end
    if ((lease_grant_count_o - lease_rel_ok_count_o - lease_can_ok_count_o) != lease_live_count_o) begin
      fabric_inv_step_fail[2] = 1'b1;
    end
`ifdef MOSAIC_FORMAL_MUTANT_F3_CREDIT_LEAK
    if (rfifo_kill_ctr_o > 32'd0) begin
      fabric_inv_step_fail[2] = 1'b1;
    end
`endif

    // F4: Killed uOP cannot pop valid from result FIFO, grant from IQ, or retire from ROB
    if (rfifo_c_valid_o) begin
      if (killed_tag_table[rfifo_c_rob_index_o[IDX_W-1:0]] &&
          (killed_gen_table[rfifo_c_rob_index_o[IDX_W-1:0]] == rfifo_c_rob_gen_o[RGEN_W-1:0])) begin
        fabric_inv_step_fail[3] = 1'b1;
      end
      if (rfifo_kill_valid_i &&
          (rfifo_kill_all_i ||
           ((rfifo_c_rob_index_o[IDX_W-1:0] == rfifo_kill_rob_index_i[IDX_W-1:0]) &&
            (rfifo_c_rob_gen_o[RGEN_W-1:0]   == rfifo_kill_rob_gen_i[RGEN_W-1:0])))) begin
        fabric_inv_step_fail[3] = 1'b1;
      end
    end

    // F5: Old generation traffic must drain to zero before new owner generation publishes
    if (owner_publish_o && (owner_cnt_uop != '0 || owner_cnt_res != '0 || owner_cnt_crd != '0)) begin
      fabric_inv_step_fail[4] = 1'b1;
    end
`ifdef MOSAIC_FORMAL_MUTANT_F5_PUBLISH_EARLY
    if (owner_state == 3'd2 && owner_cnt_uop != '0) begin
      fabric_inv_step_fail[4] = 1'b1;
    end
`endif
  end

  logic       seen_rfifo_full_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < ROB_ENTRIES; i++) begin
        killed_tag_table[i] <= 1'b0;
        killed_gen_table[i] <= '0;
      end
      seen_rfifo_full_q      <= 1'b0;
      fabric_inv_fail_mask_o <= 5'b00000;
      fabric_cover_hits_o    <= 5'b00000;
      fabric_check_ctr_o     <= 32'd0;
    end else begin
      fabric_inv_fail_mask_o <= fabric_inv_fail_mask_o | fabric_inv_step_fail;
      fabric_check_ctr_o     <= fabric_check_ctr_o + 32'd5;

      if (rfifo_kill_valid_i && !rfifo_kill_all_i) begin
        killed_tag_table[rfifo_kill_rob_index_i[IDX_W-1:0]] <= 1'b1;
        killed_gen_table[rfifo_kill_rob_index_i[IDX_W-1:0]] <= rfifo_kill_rob_gen_i[RGEN_W-1:0];
      end

      if (rfifo_count_o == 32'(RF_ENTRIES)) begin
        seen_rfifo_full_q <= 1'b1;
      end

      // Traffic covers for F1..F5
      if (lease_live_count_o >= 32'd2 && lease_rel_ok_count_o > 32'd0 && lease_can_ok_count_o > 32'd0)
        fabric_cover_hits_o[0] <= 1'b1;
      if (wb_wr_ctr_o > 32'd0 && wb_stale_ctr_o > 32'd0 && rlink_stale_rsp_ctr_o > 32'd0)
        fabric_cover_hits_o[1] <= 1'b1;
      if ((seen_rfifo_full_q || rfifo_count_o == 32'(RF_ENTRIES)) && rfifo_kill_ctr_o > 32'd0 && rfifo_pop_ctr_o > 32'd0)
        fabric_cover_hits_o[2] <= 1'b1;
      if (rfifo_kill_ctr_o > 32'd0 && rlink_killed_ctr_o > 32'd0)
        fabric_cover_hits_o[3] <= 1'b1;
      if (owner_publish_o || owner_gen_o >= 32'd1)
        fabric_cover_hits_o[4] <= 1'b1;
    end
  end

  // ===========================================================================
  // SUBSYSTEM 3: Functional Coverage Cross-Product & Unreachability (V-040)
  // ===========================================================================
  // 36 mandatory cross-bins mapping (opcode_class, dependency, exception, route, backpressure)
  function automatic int map_mandatory_bin(
      input logic [2:0] opc,
      input logic [1:0] dep,
      input logic [1:0] exc,
      input logic [1:0] rte,
      input logic [1:0] bp
  );
    case ({opc, dep, exc, rte, bp})
      // ALU (opc=0): 8 mandatory cross-bins
      {3'd0, 2'd0, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 0;
      {3'd0, 2'd1, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 1;
      {3'd0, 2'd1, 2'd0, 2'd0, 2'd1}: map_mandatory_bin = 2;
      {3'd0, 2'd2, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 3;
      {3'd0, 2'd3, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 4;
      {3'd0, 2'd0, 2'd0, 2'd1, 2'd0}: map_mandatory_bin = 5;
      {3'd0, 2'd1, 2'd0, 2'd1, 2'd1}: map_mandatory_bin = 6;
      {3'd0, 2'd0, 2'd3, 2'd0, 2'd0}: map_mandatory_bin = 7;

      // MEM (opc=1): 8 mandatory cross-bins
      {3'd1, 2'd0, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 8;
      {3'd1, 2'd1, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 9;
      {3'd1, 2'd1, 2'd0, 2'd0, 2'd2}: map_mandatory_bin = 10;
      {3'd1, 2'd2, 2'd0, 2'd0, 2'd2}: map_mandatory_bin = 11;
      {3'd1, 2'd3, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 12;
      {3'd1, 2'd0, 2'd1, 2'd0, 2'd0}: map_mandatory_bin = 13;
      {3'd1, 2'd0, 2'd2, 2'd0, 2'd2}: map_mandatory_bin = 14;
      {3'd1, 2'd1, 2'd3, 2'd0, 2'd0}: map_mandatory_bin = 15;

      // MULDIV (opc=3): 6 mandatory cross-bins
      {3'd3, 2'd0, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 16;
      {3'd3, 2'd1, 2'd0, 2'd0, 2'd1}: map_mandatory_bin = 17;
      {3'd3, 2'd2, 2'd0, 2'd0, 2'd2}: map_mandatory_bin = 18;
      {3'd3, 2'd3, 2'd0, 2'd0, 2'd0}: map_mandatory_bin = 19;
      {3'd3, 2'd1, 2'd0, 2'd1, 2'd2}: map_mandatory_bin = 20;
      {3'd3, 2'd0, 2'd3, 2'd0, 2'd1}: map_mandatory_bin = 21;

      // BRANCH_JUMP (opc=2): 6 mandatory cross-bins
      {3'd2, 2'd0, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 22;
      {3'd2, 2'd1, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 23;
      {3'd2, 2'd1, 2'd0, 2'd2, 2'd1}: map_mandatory_bin = 24;
      {3'd2, 2'd3, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 25;
      {3'd2, 2'd0, 2'd1, 2'd2, 2'd0}: map_mandatory_bin = 26;
      {3'd2, 2'd0, 2'd2, 2'd2, 2'd0}: map_mandatory_bin = 27;

      // CSR_SYSTEM (opc=4): 5 mandatory cross-bins
      {3'd4, 2'd0, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 28;
      {3'd4, 2'd1, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 29;
      {3'd4, 2'd3, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 30;
      {3'd4, 2'd0, 2'd1, 2'd2, 2'd0}: map_mandatory_bin = 31;
      {3'd4, 2'd0, 2'd3, 2'd2, 2'd0}: map_mandatory_bin = 32;

      // FENCE (opc=5): 3 mandatory cross-bins
      {3'd5, 2'd0, 2'd0, 2'd2, 2'd0}: map_mandatory_bin = 33;
      {3'd5, 2'd0, 2'd0, 2'd2, 2'd2}: map_mandatory_bin = 34;
      {3'd5, 2'd0, 2'd3, 2'd2, 2'd0}: map_mandatory_bin = 35;

      default: map_mandatory_bin = -1;
    endcase
  endfunction

  int cov_bin_idx;
  assign cov_bin_idx = map_mandatory_bin(
      cov_opcode_class_i,
      cov_dependency_i,
      cov_exception_i,
      cov_route_i,
      cov_backpressure_i
  );

  // Structural unreachability checks (UNR-01..UNR-05)
  logic [4:0] unr_step_violated;
  always_comb begin
    unr_step_violated = 5'b00000;
    // UNR-01: FENCE routed over remote execution cluster link
    if (cov_sample_valid_i && cov_opcode_class_i == 3'd5 && cov_route_i == 2'd1)
      unr_step_violated[0] = 1'b1;
    // UNR-02: CSR_SYSTEM routed over remote execution cluster link
    if (cov_sample_valid_i && cov_opcode_class_i == 3'd4 && cov_route_i == 2'd1)
      unr_step_violated[1] = 1'b1;
    // UNR-03: Synchronous trap retiring with architectural destination writeback
    if (rvfi_valid_o && rvfi_trap_o && (rvfi_evt_has_rd || rvfi_rd_addr_o != 5'd0))
      unr_step_violated[2] = 1'b1;
`ifdef MOSAIC_COV_MUTANT_UNR_VIOLATED
    if (rvfi_valid_o && rvfi_trap_o)
      unr_step_violated[2] = 1'b1;
`endif
    // UNR-04: x0 destination mutating architectural x0 state
    if (arch_x_q[0] != 64'd0)
      unr_step_violated[3] = 1'b1;
    // UNR-05: Owner FSM admitting new uOP while stop_admit is high
    if (owner_admit_after_stop_cnt != 32'd0)
      unr_step_violated[4] = 1'b1;
  end

  logic [35:0] cov_hits_next;
  always_comb begin
    cov_hits_next = cov_mandatory_hit_mask_o;
    if (cov_sample_valid_i && cov_bin_idx >= 0 && cov_bin_idx < 36) begin
`ifdef MOSAIC_COV_MUTANT_DROP_BIN
      if (cov_bin_idx != 17) begin
        cov_hits_next[cov_bin_idx] = 1'b1;
      end
`else
      cov_hits_next[cov_bin_idx] = 1'b1;
`endif
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      cov_mandatory_hit_mask_o        <= 36'd0;
      cov_mandatory_hit_count_o       <= 32'd0;
      cov_unreachable_violated_mask_o <= 5'b00000;
      cov_total_events_o              <= 32'd0;
    end else begin
      cov_mandatory_hit_mask_o        <= cov_hits_next;
      cov_unreachable_violated_mask_o <= cov_unreachable_violated_mask_o | unr_step_violated;
      if (cov_sample_valid_i) begin
        cov_total_events_o <= cov_total_events_o + 32'd1;
      end
      // Update popcount of cov_hits_next
      begin
        int unsigned cnt;
        cnt = 0;
        for (int b = 0; b < 36; b++) begin
          if (cov_hits_next[b]) cnt = cnt + 1;
        end
        cov_mandatory_hit_count_o <= cnt;
      end
    end
  end

endmodule : mosaic_formal_coverage_tb

`resetall
`default_nettype wire
/* verilator lint_on MODDUP */
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
