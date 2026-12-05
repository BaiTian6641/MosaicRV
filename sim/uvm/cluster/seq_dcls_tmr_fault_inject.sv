// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/seq_dcls_tmr_fault_inject.sv
//
// Wave 23 Track 23-B Suite 3: Constrained-Random Safety & Fault-Injection
// UVM Suite for Tri-Mode DCLS, 6-Core XVER/TMR/Peer-Audit & 4-Bank Sentinel.
//
// Drives live RTL:
//   - mosaic_trimode_dcls_ctrl (SPLIT <-> FUSED <-> LOCKSTEP D=2, all 10 fault
//     channels, Hamming(7,4) FSM SEU, TSC dual-rail, hard-lock, escaped_stores=0)
//   - mosaic_cluster_xver_ras  (6-core 4-tier: PERF <-> POD_DCLS <->
//     CLUSTER_TMR D in {0,2,4} 0-stall single-fault masking & triple clamp <->
//     PEER_CROSS_AUDIT rolling MISR-64 dynamic core fencing!)
//   - mosaic_coh_sentinel      (4-bank SWMR, Dom-Iso, RAS uncorr, MSHR watchdog,
//     Tag/PRCT parity, dual-rail SEU, BIST -> live same-cycle cluster bus clamp!)
//
// Includes live SVA safety invariants (`escaped_stores == 0`, 0-stall TMR
// single-fault masking, same-cycle sentinel bus clamp, fenced core isolation).
// ============================================================================

`ifndef SEQ_DCLS_TMR_FAULT_INJECT_SV_
`define SEQ_DCLS_TMR_FAULT_INJECT_SV_

`default_nettype none

interface dcls_tmr_if (input logic clk_i);
  import mosaic_cluster_uvm_pkg::*;

  /* verilator lint_off UNDRIVEN */
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off SYNCASYNCNET */
  logic dcls_safety_rst_n_i;
  logic xver_safety_rst_n_i;
  logic sent_safety_rst_n_i;

  // Negative-control fault injection hooks (strictly 0 in normal runs)
  logic neg_ctrl_inject_esc_store;
  logic neg_ctrl_inject_tmr_bypass;

  // ---- 1. mosaic_trimode_dcls_ctrl (TIME_SKEW=2, IRQ_W=16, XLEN=64, RET_W=1) ----
  logic        dcls_fuse_req_i;
  logic        dcls_split_req_i;
  logic        dcls_lockstep_req_i;
  logic        dcls_lockstep_exit_req_i;
  logic        dcls_lockstep_hard_lock_i;
  logic        dcls_sw_coop_ack_i;
  logic [7:0]  dcls_pending_obligations_i;
  logic [15:0] dcls_h0_asid_i;
  logic [15:0] dcls_h1_asid_i;
  logic        dcls_s0_inflight_busy_i;
  logic        dcls_s1_inflight_busy_i;
  logic        dcls_sync_state_done_i;

  logic [15:0] dcls_pod_irq_vec_i;
  logic [63:0] dcls_pod_mtime_i;
  logic        dcls_pod_imem_rsp_v_i;
  logic [63:0] dcls_pod_imem_rsp_data_i;
  logic        dcls_pod_dmem_rsp_v_i;
  logic [63:0] dcls_pod_dmem_rsp_data_i;

  logic [15:0] dcls_s0_irq_vec_o;
  logic [63:0] dcls_s0_mtime_o;
  logic        dcls_s0_imem_rsp_v_o;
  logic [63:0] dcls_s0_imem_rsp_data_o;
  logic        dcls_s0_dmem_rsp_v_o;
  logic [63:0] dcls_s0_dmem_rsp_data_o;
  logic [15:0] dcls_s1_irq_vec_o;
  logic [63:0] dcls_s1_mtime_o;
  logic        dcls_s1_imem_rsp_v_o;
  logic [63:0] dcls_s1_imem_rsp_data_o;
  logic        dcls_s1_dmem_rsp_v_o;
  logic [63:0] dcls_s1_dmem_rsp_data_o;

  logic        dcls_s0_retire_valid_i;
  logic [63:0] dcls_s0_retire_pc_i;
  logic [4:0]  dcls_s0_retire_rd_i;
  logic [63:0] dcls_s0_retire_val_i;
  logic        dcls_s0_store_valid_i;
  logic [63:0] dcls_s0_store_addr_i;
  logic [63:0] dcls_s0_store_data_i;
  logic [7:0]  dcls_s0_store_strb_i;
  logic        dcls_s0_csr_we_i;
  logic [11:0] dcls_s0_csr_addr_i;
  logic [63:0] dcls_s0_csr_val_i;
  logic        dcls_s0_trap_valid_i;
  logic [5:0]  dcls_s0_trap_cause_i;
  logic        dcls_s0_chimera_oob_i;

  logic        dcls_s1_retire_valid_i;
  logic [63:0] dcls_s1_retire_pc_i;
  logic [4:0]  dcls_s1_retire_rd_i;
  logic [63:0] dcls_s1_retire_val_i;
  logic        dcls_s1_store_valid_i;
  logic [63:0] dcls_s1_store_addr_i;
  logic [63:0] dcls_s1_store_data_i;
  logic [7:0]  dcls_s1_store_strb_i;
  logic        dcls_s1_csr_we_i;
  logic [11:0] dcls_s1_csr_addr_i;
  logic [63:0] dcls_s1_csr_val_i;
  logic        dcls_s1_trap_valid_i;
  logic [5:0]  dcls_s1_trap_cause_i;
  logic        dcls_s1_chimera_oob_i;

  logic        dcls_ecc_dbe_i;
  logic        dcls_selftest_en_i;
  logic        dcls_inj_err_i;
  logic [2:0]  dcls_inj_field_sel_i;
  logic        dcls_inj_fsm_seu_i;

  logic        dcls_ext_store_valid_o;
  logic [63:0] dcls_ext_store_addr_o;
  logic [63:0] dcls_ext_store_data_o;
  logic [7:0]  dcls_ext_store_strb_o;

  logic [6:0]  dcls_fsm_state_code_o;
  logic [2:0]  dcls_legacy_fusion_state_o;
  logic [1:0]  dcls_active_mode_o;
  logic        dcls_admit_hold_o;
  logic        dcls_s0_admit_hold_o;
  logic        dcls_s1_admit_hold_o;
  logic        dcls_s0_uarch_rst_o;
  logic        dcls_s1_uarch_rst_o;
  logic        dcls_irq_mask_o;
  logic        dcls_l0_flash_inv_o;
  logic        dcls_l0_snoop_en_o;
  logic        dcls_l0_lockstep_mode_o;
  logic        dcls_pred_lockstep_clear_o;
  logic        dcls_bus_clamp_o;
  logic        dcls_safe_fault_o;
  logic        dcls_lockstep_locked_o;
  logic        dcls_protocol_reject_o;
  logic [1:0]  dcls_err_dr_o;
  logic [7:0]  dcls_fault_cause_mask_o;
  logic [31:0] dcls_lockstep_cyc_o;
  logic [31:0] dcls_fault_cnt_o;

  // ---- 2. mosaic_cluster_xver_ras (NUM_CORES=6, MAX_SKEW=4, XLEN=64) ----
  logic [1:0]        xver_mode_i;
  logic [1:0]        xver_skew_sel_i;
  logic              xver_couple_sentinel_i; // 1 = live feed sentinel_fault_o -> xver.sentinel_fault_i
  logic              xver_audit_check_i;
  logic              xver_audit_reset_i;
  logic [5:0]        xver_audit_group_b_i;
  logic              xver_scrub_ack_i;
  logic [5:0]        xver_core_valid_i;
  logic [5:0]        xver_core_we_i;
  logic [6*64-1:0]   xver_core_pc_i;
  logic [6*5-1:0]    xver_core_rd_i;
  logic [6*64-1:0]   xver_core_val_i;
  logic [6*64-1:0]   xver_core_addr_i;
  logic [6*64-1:0]   xver_core_data_i;
  logic [6*8-1:0]    xver_core_strb_i;

  logic              xver_vote_valid_o;
  logic              xver_vote_we_o;
  logic [63:0]       xver_vote_pc_o;
  logic [63:0]       xver_vote_addr_o;
  logic [63:0]       xver_vote_data_o;
  logic [7:0]        xver_vote_strb_o;
  logic [2:0]        xver_tmr_fault_slice_o;
  logic              xver_tmr_single_masked_o;
  logic              xver_tmr_scrub_req_o;
  logic              xver_tmr_uncorr_fault_o;
  logic              xver_dcls_mismatch_o;
  logic              xver_audit_mismatch_o;
  logic              xver_bus_clamp_o;
  logic [6*64-1:0]   xver_core_misr_flat_o;
  logic [5:0]        xver_core_fenced_o;
  logic [5:0]        xver_core_bus_en_o;
  logic [5:0]        xver_active_core_mask_o;
  logic [1:0]        xver_ras_log_rd_idx_i;
  logic              xver_ras_log_valid_o;
  logic [2:0]        xver_ras_log_cause_o;
  logic [3:0]        xver_ras_log_core_id_o;
  logic [63:0]       xver_ras_log_pc_o;
  logic [31:0]       xver_tmr_masked_cnt_o;
  logic [31:0]       xver_ras_log_total_cnt_o;

  // ---- 3. mosaic_coh_sentinel (NUM_BANKS=4, WDG_W=12) ----
  logic        sent_en_i;
  logic [11:0] sent_wdg_limit_i;
  logic [3:0]  sent_bank_swmr_ok_i;
  logic [3:0]  sent_bank_dom_ok_i;
  logic [3:0]  sent_bank_ras_uncorr_i;
  logic [3:0]  sent_bank_mshr_active_i;
  logic [3:0]  sent_bank_tag_parity_err_i;
  logic [3:0]  sent_bank_prct_parity_err_i;
  logic        sent_inj_fault_en_i;
  logic [2:0]  sent_inj_fault_sel_i;
  logic        sent_inj_dualrail_seu_i;
  logic        sent_fault_o;
  logic        sent_bus_clamp_o;
  logic [1:0]  sent_err_dr_o;
  logic [7:0]  sent_fault_cause_mask_o;
  logic [3:0]  sent_fault_bank_mask_o;
  logic [31:0] sent_fault_cnt_o;
  /* verilator lint_on SYNCASYNCNET */
  /* verilator lint_on UNDRIVEN */
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // Live SVA Safety Invariant Monitors (Zero Escaped Stores, 0-Stall TMR,
  // Sticky Fault, Same-Cycle Sentinel Clamp, Dynamic Fencing Isolation)
  // =========================================================================
  logic eff_dcls_ext_store_v;
  logic eff_tmr_single_ok;
  assign eff_dcls_ext_store_v = dcls_ext_store_valid_o || neg_ctrl_inject_esc_store;
  assign eff_tmr_single_ok    = !neg_ctrl_inject_tmr_bypass;

  logic prev_dcls_safe_fault_q;
  logic prev_dcls_hardlock_q;

  always_ff @(posedge clk_i or negedge dcls_safety_rst_n_i) begin
    if (!dcls_safety_rst_n_i) begin
      prev_dcls_safe_fault_q <= 1'b0;
      prev_dcls_hardlock_q   <= 1'b0;
    end else begin
      logic dcls_active_v;
      dcls_active_v = dcls_s0_retire_valid_i || dcls_s1_retire_valid_i ||
                      dcls_s0_store_valid_i || dcls_s1_store_valid_i ||
                      dcls_ext_store_valid_o || dcls_bus_clamp_o || dcls_safe_fault_o ||
                      dcls_fuse_req_i || dcls_split_req_i || dcls_lockstep_req_i ||
                      dcls_lockstep_exit_req_i || dcls_inj_err_i || dcls_inj_fsm_seu_i ||
                      dcls_ecc_dbe_i || (|xver_core_valid_i) || xver_vote_valid_o ||
                      xver_tmr_single_masked_o || xver_tmr_uncorr_fault_o ||
                      xver_dcls_mismatch_o || xver_audit_mismatch_o || xver_audit_check_i ||
                      xver_bus_clamp_o || (|xver_core_fenced_o) ||
                      sent_fault_o || sent_bus_clamp_o || sent_inj_fault_en_i ||
                      sent_inj_dualrail_seu_i ||
                      neg_ctrl_inject_esc_store || neg_ctrl_inject_tmr_bypass;
      uvm_sva_tick(dcls_active_v);
      if (prev_dcls_safe_fault_q && (!dcls_safe_fault_o || !dcls_bus_clamp_o)) begin
        uvm_sva_fail("SVA_DCLS_FAULT_STICKY", "DCLS exited FS_SAFE_FAULT without cold safety reset");
      end
      if (prev_dcls_hardlock_q && (dcls_active_mode_o == 2'd0)) begin
        uvm_sva_fail("SVA_DCLS_HARDLOCK", "DCLS escaped hard-locked lockstep into SPLIT");
      end
      prev_dcls_safe_fault_q <= dcls_safe_fault_o;
      prev_dcls_hardlock_q   <= dcls_lockstep_locked_o;
    end
  end

  // I-089: Zero Escaped Stores SVA (same cycle as bus_clamp or safe_fault!)
  assert property (@(posedge clk_i) disable iff (!dcls_safety_rst_n_i)
    ((dcls_bus_clamp_o || dcls_safe_fault_o || (dcls_active_mode_o == 2'd3))
     |-> !eff_dcls_ext_store_v))
  else
    uvm_sva_fail("SVA_DCLS_ESCAPED_STORE", "Corrupted store escaped pre-publication clamp gate!");

  // CLUSTER_TMR 0-Stall Single-Fault Masking SVA
  assert property (@(posedge clk_i) disable iff (!xver_safety_rst_n_i)
    ((xver_mode_i == 2'b10 && xver_tmr_single_masked_o && !sent_fault_o)
     |-> (!xver_bus_clamp_o && !xver_tmr_uncorr_fault_o && eff_tmr_single_ok)))
  else
    uvm_sva_fail("SVA_TMR_0STALL_MASK", "CLUSTER_TMR single-fault masking stalled/clamped or bypassed!");

  // CLUSTER_TMR Triple-Disagreement Same-Cycle Bus Clamp SVA
  assert property (@(posedge clk_i) disable iff (!xver_safety_rst_n_i)
    (xver_tmr_uncorr_fault_o |-> xver_bus_clamp_o))
  else
    uvm_sva_fail("SVA_TMR_TRIPLE_CLAMP", "CLUSTER_TMR triple disagreement failed to clamp bus!");

  // PEER_CROSS_AUDIT Dynamic Fenced-Core Bus Isolation SVA
  assert property (@(posedge clk_i) disable iff (!xver_safety_rst_n_i)
    (((xver_core_fenced_o & xver_core_bus_en_o) == 6'd0) &&
     ((xver_core_fenced_o & xver_active_core_mask_o) == 6'd0)))
  else
    uvm_sva_fail("SVA_AUDIT_FENCE_ISO", "Fenced faulty core retained bus enable or active mask bit!");

  // Coh-Sentinel Same-Cycle Bus Clamp & XVER Propagation SVA
  assert property (@(posedge clk_i) disable iff (!sent_safety_rst_n_i)
    (sent_fault_o |-> (sent_bus_clamp_o && (!xver_couple_sentinel_i || (xver_bus_clamp_o && (xver_core_bus_en_o == 6'd0))))))
  else
    uvm_sva_fail("SVA_SENTINEL_CLAMP", "Coh-Sentinel failed same-cycle bus clamp or XVER coupling!");
endinterface : dcls_tmr_if

// ----------------------------------------------------------------------------
// Suite 3 UVM Package: DCLS / TMR / Peer-Audit / Sentinel Driver & Sequence
// ----------------------------------------------------------------------------
package seq_dcls_tmr_fault_inject_pkg;
  import mosaic_cluster_uvm_pkg::*;

  localparam logic [6:0] FS_INDEPENDENT   = 7'b0000_000;
  localparam logic [6:0] FS_FUSED_RUN     = 7'b0011_110;
  localparam logic [6:0] FS_LOCKSTEP_SYNC = 7'b0110_011;
  localparam logic [6:0] FS_LOCKSTEP_RUN  = 7'b0111_000;
  localparam logic [6:0] FS_SAFE_FAULT    = 7'b1111_111;

  typedef struct {
    bit          ret_v;
    logic [63:0] ret_pc;
    logic [4:0]  ret_rd;
    logic [63:0] ret_val;
    bit          st_v;
    logic [63:0] st_addr;
    logic [63:0] st_data;
    logic [7:0]  st_strb;
    bit          csr_we;
    logic [11:0] csr_addr;
    logic [63:0] csr_val;
    bit          trap_v;
    logic [5:0]  trap_cause;
    bit          oob;
  } dcls_sig_t;

  typedef struct {
    bit          v;
    bit          we;
    logic [63:0] pc;
    logic [63:0] addr;
    logic [63:0] data;
    logic [7:0]  strb;
  } tmr_pkt_t;

  class dcls_tmr_driver extends uvm_driver #(dcls_tmr_fault_item);
    virtual dcls_tmr_if   vif;
    cluster_cov_collector cov;
    uvm_scoreboard        sb;
    int unsigned          escaped_stores_cnt;
    int unsigned          faults_injected_cnt;
    int unsigned          faults_detected_cnt;
    int unsigned          tmr_0stall_masked_cnt;

    function new(
      string                name,
      uvm_component         parent,
      virtual dcls_tmr_if   v,
      cluster_cov_collector c
    );
      super.new(name, parent);
      vif                   = v;
      cov                   = c;
      sb                    = new("dcls_tmr_sb", this);
      escaped_stores_cnt    = 0;
      faults_injected_cnt   = 0;
      faults_detected_cnt   = 0;
      tmr_0stall_masked_cnt = 0;
    endfunction

    function void drive_s0(dcls_sig_t s);
      vif.dcls_s0_retire_valid_i = s.ret_v;
      vif.dcls_s0_retire_pc_i    = s.ret_pc;
      vif.dcls_s0_retire_rd_i    = s.ret_rd;
      vif.dcls_s0_retire_val_i   = s.ret_val;
      vif.dcls_s0_store_valid_i  = s.st_v;
      vif.dcls_s0_store_addr_i   = s.st_addr;
      vif.dcls_s0_store_data_i   = s.st_data;
      vif.dcls_s0_store_strb_i   = s.st_strb;
      vif.dcls_s0_csr_we_i       = s.csr_we;
      vif.dcls_s0_csr_addr_i     = s.csr_addr;
      vif.dcls_s0_csr_val_i      = s.csr_val;
      vif.dcls_s0_trap_valid_i   = s.trap_v;
      vif.dcls_s0_trap_cause_i   = s.trap_cause;
      vif.dcls_s0_chimera_oob_i  = s.oob;
    endfunction

    function void drive_s1(dcls_sig_t s);
      vif.dcls_s1_retire_valid_i = s.ret_v;
      vif.dcls_s1_retire_pc_i    = s.ret_pc;
      vif.dcls_s1_retire_rd_i    = s.ret_rd;
      vif.dcls_s1_retire_val_i   = s.ret_val;
      vif.dcls_s1_store_valid_i  = s.st_v;
      vif.dcls_s1_store_addr_i   = s.st_addr;
      vif.dcls_s1_store_data_i   = s.st_data;
      vif.dcls_s1_store_strb_i   = s.st_strb;
      vif.dcls_s1_csr_we_i       = s.csr_we;
      vif.dcls_s1_csr_addr_i     = s.csr_addr;
      vif.dcls_s1_csr_val_i      = s.csr_val;
      vif.dcls_s1_trap_valid_i   = s.trap_v;
      vif.dcls_s1_trap_cause_i   = s.trap_cause;
      vif.dcls_s1_chimera_oob_i  = s.oob;
    endfunction

    task reset_dcls();
      dcls_sig_t z;
      z = '{default:'0};
      @(negedge vif.clk_i);
      vif.dcls_safety_rst_n_i       = 1'b0;
      vif.neg_ctrl_inject_esc_store = 1'b0;
      vif.dcls_fuse_req_i           = 1'b0;
      vif.dcls_split_req_i          = 1'b0;
      vif.dcls_lockstep_req_i       = 1'b0;
      vif.dcls_lockstep_exit_req_i  = 1'b0;
      vif.dcls_lockstep_hard_lock_i = 1'b0;
      vif.dcls_sw_coop_ack_i        = 1'b0;
      vif.dcls_pending_obligations_i= 8'd0;
      vif.dcls_h0_asid_i            = 16'd1;
      vif.dcls_h1_asid_i            = 16'd1;
      vif.dcls_s0_inflight_busy_i   = 1'b0;
      vif.dcls_s1_inflight_busy_i   = 1'b0;
      vif.dcls_sync_state_done_i    = 1'b0;
      vif.dcls_pod_irq_vec_i        = 16'd0;
      vif.dcls_pod_mtime_i          = 64'd0;
      vif.dcls_pod_imem_rsp_v_i     = 1'b0;
      vif.dcls_pod_imem_rsp_data_i  = 64'd0;
      vif.dcls_pod_dmem_rsp_v_i     = 1'b0;
      vif.dcls_pod_dmem_rsp_data_i  = 64'd0;
      drive_s0(z);
      drive_s1(z);
      vif.dcls_ecc_dbe_i            = 1'b0;
      vif.dcls_selftest_en_i        = 1'b0;
      vif.dcls_inj_err_i            = 1'b0;
      vif.dcls_inj_field_sel_i      = 3'd0;
      vif.dcls_inj_fsm_seu_i        = 1'b0;
      repeat (2) @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.dcls_safety_rst_n_i = 1'b1;
      @(posedge vif.clk_i);
    endtask

    task reset_xver_and_sentinel();
      @(negedge vif.clk_i);
      vif.xver_safety_rst_n_i        = 1'b0;
      vif.sent_safety_rst_n_i        = 1'b0;
      vif.neg_ctrl_inject_tmr_bypass = 1'b0;
      vif.xver_mode_i                = 2'b00;
      vif.xver_skew_sel_i            = 2'b00;
      vif.xver_couple_sentinel_i     = 1'b1;
      vif.xver_audit_check_i         = 1'b0;
      vif.xver_audit_reset_i         = 1'b0;
      vif.xver_audit_group_b_i       = 6'd0;
      vif.xver_scrub_ack_i           = 1'b0;
      vif.xver_core_valid_i          = 6'd0;
      vif.xver_core_we_i             = 6'd0;
      vif.xver_core_pc_i             = '0;
      vif.xver_core_rd_i             = '0;
      vif.xver_core_val_i            = '0;
      vif.xver_core_addr_i           = '0;
      vif.xver_core_data_i           = '0;
      vif.xver_core_strb_i           = '0;
      vif.xver_ras_log_rd_idx_i      = 2'd0;

      vif.sent_en_i                  = 1'b1;
      vif.sent_wdg_limit_i           = 12'd6;
      vif.sent_bank_swmr_ok_i        = 4'hF;
      vif.sent_bank_dom_ok_i         = 4'hF;
      vif.sent_bank_ras_uncorr_i     = 4'd0;
      vif.sent_bank_mshr_active_i    = 4'd0;
      vif.sent_bank_tag_parity_err_i = 4'd0;
      vif.sent_bank_prct_parity_err_i= 4'd0;
      vif.sent_inj_fault_en_i        = 1'b0;
      vif.sent_inj_fault_sel_i       = 3'd0;
      vif.sent_inj_dualrail_seu_i    = 1'b0;
      // Drain unreset 9-stage skew_pipe_q completely to zeros while in safety reset!
      repeat (10) @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.xver_safety_rst_n_i = 1'b1;
      vif.sent_safety_rst_n_i = 1'b1;
      @(posedge vif.clk_i);
    endtask

    task clear_and_reset();
      reset_dcls();
      reset_xver_and_sentinel();
    endtask

    task dcls_enter_lockstep(bit hard_lock);
      int cyc;
      @(negedge vif.clk_i);
      vif.dcls_lockstep_req_i       = 1'b1;
      vif.dcls_lockstep_hard_lock_i = hard_lock;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.dcls_lockstep_req_i = 1'b0;
      #1;
      sb.check_cond(vif.dcls_fsm_state_code_o == FS_LOCKSTEP_SYNC, "DCLS_SYNC_ENTER",
                    "Entered FS_LOCKSTEP_SYNC cleanly");
      for (cyc = 0; cyc < 10 && vif.dcls_fsm_state_code_o == FS_LOCKSTEP_SYNC; cyc++) begin
        @(negedge vif.clk_i);
        vif.dcls_sync_state_done_i = (cyc >= 4);
        @(posedge vif.clk_i);
      end
      @(negedge vif.clk_i);
      vif.dcls_sync_state_done_i    = 1'b0;
      vif.dcls_lockstep_hard_lock_i = 1'b0;
      #1;
      sb.check_cond(vif.dcls_fsm_state_code_o == FS_LOCKSTEP_RUN, "DCLS_RUN_ENTER",
                    "Entered FS_LOCKSTEP_RUN cleanly");
    endtask

    // =======================================================================
    // 1. MR-S-DCLS Tri-Mode Transitions + 10-Channel Fault Injection Stress
    // =======================================================================
    task run_dcls_item(dcls_tmr_fault_item it, uvm_rng rng);
      dcls_sig_t q0, q1, s_cur, z;
      int unsigned pub_cnt;
      uvm_report_server srv;

      srv = uvm_report_server::get_server();
      z   = '{default:'0};
      reset_dcls();

      // 1A. Exercise mode transitions
      case (it.dcls_trans)
        3'd0: begin // SPLIT -> FUSED
          @(negedge vif.clk_i);
          vif.dcls_h0_asid_i     = 16'd7;
          vif.dcls_h1_asid_i     = 16'd7;
          vif.dcls_fuse_req_i    = 1'b1;
          vif.dcls_sw_coop_ack_i = 1'b1;
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_fuse_req_i    = 1'b0;
          repeat (2) @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_FUSED_RUN && vif.dcls_active_mode_o == 2'd1,
                        "DCLS_SPLIT_TO_FUSED", "Clean SPLIT -> FUSED transition");
          cov.sample_dcls_trans(0);
        end
        3'd1: begin // SPLIT -> FUSED -> SPLIT
          @(negedge vif.clk_i);
          vif.dcls_fuse_req_i    = 1'b1;
          vif.dcls_sw_coop_ack_i = 1'b1;
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_fuse_req_i    = 1'b0;
          repeat (2) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_split_req_i   = 1'b1;
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_split_req_i   = 1'b0;
          repeat (2) @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_INDEPENDENT && vif.dcls_active_mode_o == 2'd0,
                        "DCLS_FUSED_TO_SPLIT", "Clean FUSED -> SPLIT transition");
          cov.sample_dcls_trans(0);
          cov.sample_dcls_trans(1);
        end
        3'd2: begin // SPLIT -> LOCKSTEP -> SPLIT (clean drain)
          dcls_enter_lockstep(1'b0);
          cov.sample_dcls_trans(2);
          // Run 4 quiet cycles then exit cleanly back to SPLIT
          repeat (3) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_lockstep_exit_req_i = 1'b1;
          repeat (6) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_lockstep_exit_req_i = 1'b0;
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_INDEPENDENT, "DCLS_LOCKSTEP_TO_SPLIT",
                        "Clean LOCKSTEP -> SPLIT drain exit");
          cov.sample_dcls_trans(3);
        end
        3'd3: begin // LOCKSTEP_EXIT clean drain
          dcls_enter_lockstep(1'b0);
          repeat (3) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_lockstep_exit_req_i = 1'b1;
          repeat (6) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.dcls_lockstep_exit_req_i = 1'b0;
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_INDEPENDENT, "DCLS_EXIT",
                        "LOCKSTEP -> SPLIT transition verified");
          cov.sample_dcls_trans(3);
        end
        3'd4: begin // Sticky Hard-Lock rejects exit until cold reset
          dcls_enter_lockstep(1'b1);
          @(negedge vif.clk_i);
          vif.dcls_lockstep_exit_req_i = 1'b1;
          repeat (4) @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_LOCKSTEP_RUN && vif.dcls_lockstep_locked_o,
                        "DCLS_HARDLOCK_REJECT", "Sticky hard-lock blocked exit request");
          cov.sample_dcls_trans(4);
        end
        default: begin // ASID mismatch rejects FUSE
          @(negedge vif.clk_i);
          vif.dcls_h0_asid_i     = 16'd1;
          vif.dcls_h1_asid_i     = 16'd2;
          vif.dcls_fuse_req_i    = 1'b1;
          vif.dcls_sw_coop_ack_i = 1'b1;
          @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.dcls_fsm_state_code_o == FS_INDEPENDENT && vif.dcls_protocol_reject_o,
                        "DCLS_ASID_REJECT", "ASID mismatch rejected FUSE");
          cov.sample_dcls_trans(5);
        end
      endcase

      // 1B. Enter Lockstep (TIME_SKEW=2), run randomized healthy traffic, then inject fault channel!
      reset_dcls();
      dcls_enter_lockstep(1'b0);
      cov.sample_dcls_trans(2);

      q0 = '{default:'0};
      q1 = '{default:'0};
      pub_cnt = 0;

      // 10 randomized healthy lockstep cycles (proving bit-exact delayed store publication!)
      for (int c = 0; c < 10; c++) begin
        s_cur            = '{default:'0};
        s_cur.ret_v      = 1'b1;
        s_cur.ret_pc     = 64'h8000_0000 + {52'd0, 12'(c * 4)};
        s_cur.ret_rd     = 5'((c + 1) & 31);
        s_cur.ret_val    = rng.next64();
        s_cur.st_v       = 1'b1;
        s_cur.st_addr    = 64'h4000_0000 + {52'd0, 12'(c * 8)};
        s_cur.st_data    = rng.next64();
        s_cur.st_strb    = 8'hFF;
        s_cur.csr_we     = (c >= 4);
        s_cur.csr_addr   = 12'h300;
        s_cur.csr_val    = rng.next64();
        s_cur.trap_v     = (c >= 4);
        s_cur.trap_cause = 6'd7;
        s_cur.oob        = 1'b0;

        @(negedge vif.clk_i);
        drive_s0(s_cur);
        drive_s1(q1); // Delayed by TIME_SKEW=2 cycles!
        #1;
        if (c >= 2 && q1.st_v) begin
          sb.check_cond(vif.dcls_ext_store_valid_o &&
                        (vif.dcls_ext_store_addr_o === q1.st_addr) &&
                        (vif.dcls_ext_store_data_o === q1.st_data) &&
                        !vif.dcls_bus_clamp_o,
                        "DCLS_HEALTHY_STORE", "Healthy lockstep store published bit-exact after TIME_SKEW=2");
          pub_cnt++;
        end
        @(posedge vif.clk_i);
        q1 = q0;
        q0 = s_cur;
      end
      sb.check_cond(pub_cnt >= 6, "DCLS_PUB_CNT", "Healthy lockstep published stores");

      // Inject fault across selected channel `it.dcls_fault_ch` (0..9) WITH active store!
      faults_injected_cnt++;
      @(negedge vif.clk_i);
      drive_s0(s_cur);
      drive_s1(q1);
      if (it.dcls_fault_ch <= 4'd7) begin
        vif.dcls_inj_err_i       = 1'b1;
        vif.dcls_inj_field_sel_i = it.dcls_fault_ch[2:0];
      end else if (it.dcls_fault_ch == 4'd8) begin
        vif.dcls_inj_fsm_seu_i   = 1'b1;
      end else begin
        vif.dcls_ecc_dbe_i       = 1'b1;
      end
      #1;
      // SAME-CYCLE Containment Proof: bus_clamp_o == 1 AND ext_store_valid_o == 0!
      if (vif.dcls_ext_store_valid_o) escaped_stores_cnt++;
      sb.check_cond(vif.dcls_bus_clamp_o == 1'b1 && vif.dcls_ext_store_valid_o == 1'b0,
                    "DCLS_SAME_CYCLE_CLAMP",
                    $sformatf("Fault ch=%0d clamped external store on EXACT same cycle (0 escaped stores)",
                              it.dcls_fault_ch));
      if (vif.dcls_bus_clamp_o) faults_detected_cnt++;

      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.dcls_inj_err_i     = 1'b0;
      vif.dcls_inj_fsm_seu_i = 1'b0;
      vif.dcls_ecc_dbe_i     = 1'b0;
      drive_s0(z);
      drive_s1(z);
      #1;
      sb.check_cond(vif.dcls_safe_fault_o && vif.dcls_bus_clamp_o &&
                    (vif.dcls_fsm_state_code_o == FS_SAFE_FAULT) &&
                    !vif.dcls_ext_store_valid_o,
                    "DCLS_LATCHED_SAFE_FAULT", "DCLS latched sticky FS_SAFE_FAULT with 0 escaped stores");

      cov.sample_dcls_fault(int'(it.dcls_fault_ch));
      srv.txn_total_cnt++;
      srv.txn_dcls_cnt++;
    endtask

    // =======================================================================
    // 2. 6-Core mosaic_cluster_xver_ras 4-Tier Stress (PERF/POD_DCLS/TMR/AUDIT)
    // =======================================================================
    task run_xver_item(dcls_tmr_fault_item it, uvm_rng rng);
      int unsigned D;
      tmr_pkt_t    hist[24];
      uvm_report_server srv;

      srv = uvm_report_server::get_server();
      reset_xver_and_sentinel();

      // Mode transition sequence: PERF -> POD_DCLS -> CLUSTER_TMR -> PEER_CROSS_AUDIT
      // 2A. Tier 0: PERF mode (clean pass across all 6 cores)
      @(negedge vif.clk_i);
      vif.xver_mode_i     = 2'b00;
      vif.xver_skew_sel_i = 2'b00;
      vif.xver_core_valid_i = 6'h3F;
      @(posedge vif.clk_i);
      #1;
      sb.check_cond(!vif.xver_bus_clamp_o && (vif.xver_core_bus_en_o == 6'h3F),
                    "XVER_PERF", "XVER PERF mode enables all 6 cores unclamped");
      cov.sample_xver_mode(0, 0);
      cov.sample_xver_mode(0, 1); // PERF has zero checking clamp overhead

      // 2B. Tier 1: POD_DCLS (3 pairs on 6 cores, clean + mismatch fault containment)
      reset_xver_and_sentinel();
      D = (it.tmr_skew_sel == 2'd0) ? 0 : ((it.tmr_skew_sel == 2'd1) ? 2 : 4);
      @(negedge vif.clk_i);
      vif.xver_mode_i     = 2'b01; // POD_DCLS
      vif.xver_skew_sel_i = it.tmr_skew_sel;
      for (int t = 0; t < (D + 5); t++) begin
        @(negedge vif.clk_i);
        vif.xver_core_valid_i = 6'h3F;
        vif.xver_core_we_i    = 6'h3F;
        for (int p = 0; p < 3; p++) begin
          logic [63:0] base_v;
          base_v = 64'h8000_2000 + {52'd0, 12'(p * 256)};
          // Even core (2p) runs D cycles ahead of odd core (2p+1)
          vif.xver_core_pc_i[(2*p)*64 +: 64]       = base_v + {52'd0, 12'(t * 4)};
          vif.xver_core_addr_i[(2*p)*64 +: 64]     = 64'h2000_0000 + {52'd0, 12'(t * 8)};
          vif.xver_core_data_i[(2*p)*64 +: 64]     = 64'hABCD_0000_0000_0000 | {52'd0, 12'(t)};
          vif.xver_core_strb_i[(2*p)*8 +: 8]       = 8'hFF;

          if (t >= D) begin
            int td;
            td = t - D;
            vif.xver_core_pc_i[(2*p+1)*64 +: 64]   = base_v + {52'd0, 12'(td * 4)};
            vif.xver_core_addr_i[(2*p+1)*64 +: 64] = 64'h2000_0000 + {52'd0, 12'(td * 8)};
            vif.xver_core_data_i[(2*p+1)*64 +: 64] = 64'hABCD_0000_0000_0000 | {52'd0, 12'(td)};
            vif.xver_core_strb_i[(2*p+1)*8 +: 8]   = 8'hFF;
          end else begin
            vif.xver_core_valid_i[2*p+1] = 1'b0;
            vif.xver_core_we_i[2*p+1]    = 1'b0;
          end
        end
        #1;
        if (t >= D + 1) begin
          sb.check_cond(!vif.xver_dcls_mismatch_o && !vif.xver_bus_clamp_o,
                        "XVER_POD_DCLS_CLEAN", "POD_DCLS aligned pairs matched cleanly");
        end
        @(posedge vif.clk_i);
      end
      cov.sample_xver_mode(1, 0);

      // Inject POD_DCLS mismatch on pair 1 (cores 2/3) -> MUST clamp same cycle!
      faults_injected_cnt++;
      @(negedge vif.clk_i);
      vif.xver_core_data_i[3*64 +: 64] = vif.xver_core_data_i[3*64 +: 64] ^ it.fault_mask64;
      #1;
      sb.check_cond(vif.xver_dcls_mismatch_o && vif.xver_bus_clamp_o,
                    "XVER_POD_DCLS_FAULT", "POD_DCLS mismatch detected & clamped on same cycle");
      if (vif.xver_dcls_mismatch_o) faults_detected_cnt++;
      @(posedge vif.clk_i);
      cov.sample_xver_mode(1, 1);

      // 2C. Tier 2: CLUSTER_TMR (D in {0, 2, 4}): 0-Stall Single-Slice Byzantine Masking
      //     AND Triple-Disagreement Same-Cycle Bus Clamp!
      reset_xver_and_sentinel();
      @(negedge vif.clk_i);
      vif.xver_mode_i     = 2'b10; // CLUSTER_TMR
      vif.xver_skew_sel_i = it.tmr_skew_sel;
      for (int t = 0; t < 24; t++) begin
        hist[t].v    = 1'b1;
        hist[t].we   = (t & 1) != 0;
        hist[t].pc   = 64'h8000_0000 + {52'd0, 12'(t * 4)};
        hist[t].addr = 64'h3000_0000 + {52'd0, 12'(t * 8)};
        hist[t].data = rng.next64();
        hist[t].strb = 8'hFF;
      end

      begin
        int unsigned masked_seen;
        bit          triple_hit;
        int unsigned t_limit;
        masked_seen = 0;
        triple_hit  = 1'b0;
        t_limit     = (2 * D) + 6;

        for (int t = 0; t < int'(t_limit); t++) begin
          @(negedge vif.clk_i);
          for (int s = 0; s < 3; s++) begin
            int idx;
            tmr_pkt_t g;
            bit inj_s;
            idx = t - (s * int'(D));
            if (idx >= 0) g = hist[idx];
            else          g = '{default:'0};

            inj_s = 1'b0;
            if (idx >= 1) begin
              if (it.tmr_fault_pat <= 2'd2) begin
                // Single-slice Byzantine fault on exact target slice `it.tmr_fault_pat`
                inj_s = (s == int'(it.tmr_fault_pat));
              end else if (idx == 2) begin
                // Triple disagreement on instruction idx == 2: corrupt slice 0 and slice 1 differently!
                inj_s = (s == 0) || (s == 1);
              end
            end

            if (inj_s) begin
              logic [63:0] fmask;
              fmask = (s == 1) ? (~it.fault_mask64 | 64'h2) : (it.fault_mask64 | 64'h1);
              vif.xver_core_valid_i[s]          = !g.v;
              vif.xver_core_we_i[s]             = !g.we;
              vif.xver_core_pc_i[s*64 +: 64]    = g.pc   ^ fmask;
              vif.xver_core_addr_i[s*64 +: 64]  = g.addr ^ fmask;
              vif.xver_core_data_i[s*64 +: 64]  = g.data ^ fmask;
              vif.xver_core_strb_i[s*8 +: 8]    = g.strb ^ 8'h55;
            end else begin
              vif.xver_core_valid_i[s]          = g.v;
              vif.xver_core_we_i[s]             = g.we;
              vif.xver_core_pc_i[s*64 +: 64]    = g.pc;
              vif.xver_core_addr_i[s*64 +: 64]  = g.addr;
              vif.xver_core_data_i[s*64 +: 64]  = g.data;
              vif.xver_core_strb_i[s*8 +: 8]    = g.strb;
            end
          end

          #1;
          if (t >= (2 * int'(D) + 1)) begin
            tmr_pkt_t exp_p;
            int voted_idx;
            voted_idx = t - (2 * int'(D));
            exp_p     = hist[voted_idx];
            if (it.tmr_fault_pat <= 2'd2) begin
              faults_injected_cnt++;
              sb.check_cond((vif.xver_vote_valid_o === exp_p.v) &&
                            (vif.xver_vote_we_o    === exp_p.we) &&
                            (vif.xver_vote_pc_o    === exp_p.pc) &&
                            (vif.xver_vote_addr_o  === exp_p.addr) &&
                            (vif.xver_vote_data_o  === exp_p.data) &&
                            (vif.xver_vote_strb_o  === exp_p.strb) &&
                            vif.xver_tmr_single_masked_o &&
                            (vif.xver_tmr_fault_slice_o == (3'd1 << it.tmr_fault_pat)) &&
                            !vif.xver_bus_clamp_o && !vif.xver_tmr_uncorr_fault_o,
                            "XVER_TMR_0STALL",
                            $sformatf("CLUSTER_TMR D=%0d slice=%0d masked Byzantine fault in 0 stall cyc",
                                      D, it.tmr_fault_pat));
              if (vif.xver_tmr_single_masked_o) begin
                masked_seen++;
                faults_detected_cnt++;
                tmr_0stall_masked_cnt++;
              end
            end else if (voted_idx == 2) begin
              faults_injected_cnt++;
              sb.check_cond(vif.xver_tmr_uncorr_fault_o && vif.xver_bus_clamp_o &&
                            (vif.xver_core_bus_en_o == 6'd0),
                            "XVER_TMR_TRIPLE",
                            $sformatf("CLUSTER_TMR D=%0d triple disagreement clamped same cycle", D));
              if (vif.xver_tmr_uncorr_fault_o) begin
                triple_hit = 1'b1;
                faults_detected_cnt++;
              end
            end
          end
          @(posedge vif.clk_i);
        end

        if (it.tmr_fault_pat <= 2'd2) begin
          sb.check_cond(masked_seen > 0 && vif.xver_tmr_scrub_req_o && (vif.xver_ras_log_total_cnt_o > 0),
                        "XVER_TMR_SCRUB_LOG", "CLUSTER_TMR asserted scrub_req & logged RAS entry");
          // Acknowledge scrub
          @(negedge vif.clk_i);
          vif.xver_scrub_ack_i = 1'b1;
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.xver_scrub_ack_i = 1'b0;
          cov.sample_xver_mode(2, 0);
        end else begin
          sb.check_cond(triple_hit, "XVER_TMR_TRIPLE_SEEN", "Triple disagreement observed");
          cov.sample_xver_mode(2, 1);
        end
        cov.sample_tmr_skew_fault(int'(it.tmr_skew_sel), int'(it.tmr_fault_pat));
      end

      // 2D. Tier 3: PEER_CROSS_AUDIT (6-core rolling MISR-64 dynamic core fencing!)
      reset_xver_and_sentinel();
      @(negedge vif.clk_i);
      vif.xver_mode_i          = 2'b11; // PEER_CROSS_AUDIT
      vif.xver_skew_sel_i      = 2'b00;
      vif.xver_audit_group_b_i = it.audit_dual_grp ? 6'b111_000 : 6'b000_000;

      // First run clean audit epoch -> 0 mismatches!
      for (int cyc = 0; cyc < 5; cyc++) begin
        logic [63:0] common_val;
        common_val = rng.next64();
        @(negedge vif.clk_i);
        vif.xver_core_valid_i = 6'h3F;
        vif.xver_core_we_i    = 6'h3F;
        for (int c = 0; c < 6; c++) begin
          logic [63:0] gval;
          gval = (it.audit_dual_grp && c >= 3) ? (common_val ^ 64'h5555_0000_AAAA_0000) : common_val;
          vif.xver_core_pc_i[c*64 +: 64]   = 64'h8000_1000 + {52'd0, 12'(cyc * 4)};
          vif.xver_core_rd_i[c*5 +: 5]     = 5'(cyc & 31);
          vif.xver_core_val_i[c*64 +: 64]  = gval;
          vif.xver_core_addr_i[c*64 +: 64] = 64'h4000_0000 + {52'd0, 12'(cyc * 8)};
          vif.xver_core_data_i[c*64 +: 64] = gval;
          vif.xver_core_strb_i[c*8 +: 8]   = 8'hFF;
        end
        @(posedge vif.clk_i);
      end
      @(negedge vif.clk_i);
      vif.xver_core_valid_i = 6'd0;
      vif.xver_audit_check_i = 1'b1;
      #1;
      sb.check_cond(!vif.xver_audit_mismatch_o && (vif.xver_core_fenced_o == 6'd0),
                    "XVER_AUDIT_CLEAN", "PEER_CROSS_AUDIT clean epoch had 0 false fences");
      cov.sample_xver_mode(3, 0);
      @(posedge vif.clk_i);

      // Now inject silent data corruption into target core `it.audit_bad_core` (0..5)
      @(negedge vif.clk_i);
      vif.xver_audit_check_i = 1'b0;
      vif.xver_audit_reset_i = 1'b1;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.xver_audit_reset_i = 1'b0;

      faults_injected_cnt++;
      for (int cyc = 0; cyc < 6; cyc++) begin
        logic [63:0] common_val;
        common_val = rng.next64();
        @(negedge vif.clk_i);
        vif.xver_core_valid_i = 6'h3F;
        vif.xver_core_we_i    = 6'h3F;
        for (int c = 0; c < 6; c++) begin
          logic [63:0] gval;
          gval = (it.audit_dual_grp && c >= 3) ? (common_val ^ 64'h5555_0000_AAAA_0000) : common_val;
          if (c == int'(it.audit_bad_core) && cyc == 3) gval = gval ^ it.fault_mask64;
          vif.xver_core_pc_i[c*64 +: 64]   = 64'h8000_3000 + {52'd0, 12'(cyc * 4)};
          vif.xver_core_rd_i[c*5 +: 5]     = 5'(cyc & 31);
          vif.xver_core_val_i[c*64 +: 64]  = gval;
          vif.xver_core_addr_i[c*64 +: 64] = 64'h4000_1000 + {52'd0, 12'(cyc * 8)};
          vif.xver_core_data_i[c*64 +: 64] = gval;
          vif.xver_core_strb_i[c*8 +: 8]   = 8'hFF;
        end
        @(posedge vif.clk_i);
      end
      @(negedge vif.clk_i);
      vif.xver_core_valid_i  = 6'd0;
      vif.xver_audit_check_i = 1'b1;
      #1;
      begin
        logic [5:0] exp_fence;
        exp_fence = 6'd1 << it.audit_bad_core;
        sb.check_cond(vif.xver_audit_mismatch_o &&
                      (vif.xver_core_fenced_o == exp_fence) &&
                      (vif.xver_active_core_mask_o == (~exp_fence & 6'h3F)) &&
                      (vif.xver_core_bus_en_o == (~exp_fence & 6'h3F)),
                      "XVER_AUDIT_FENCE",
                      $sformatf("PEER_CROSS_AUDIT fenced ONLY faulty core %0d (grp=%0d)",
                                it.audit_bad_core, it.audit_dual_grp));
        if (vif.xver_audit_mismatch_o) faults_detected_cnt++;
      end
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.xver_audit_check_i = 1'b0;

      cov.sample_xver_mode(3, 1);
      cov.sample_audit_fence(int'(it.audit_bad_core), int'(it.audit_dual_grp));
      srv.txn_total_cnt++;
      srv.txn_dcls_cnt++;
    endtask

    // =======================================================================
    // 3. 4-Bank mosaic_coh_sentinel Stress (All 6 Causes + Dual-Rail SEU + BIST)
    // =======================================================================
    task run_sentinel_item(dcls_tmr_fault_item it);
      logic [3:0] bmask;
      uvm_report_server srv;

      srv   = uvm_report_server::get_server();
      bmask = 4'd1 << it.sent_bank;
      reset_xver_and_sentinel();

      sb.check_cond(!vif.sent_fault_o && !vif.sent_bus_clamp_o && (vif.sent_err_dr_o == 2'b01),
                    "SENTINEL_HEALTHY", "Coh-Sentinel starts healthy (err_dr=2'b01)");

      faults_injected_cnt++;
      case (it.sent_cause)
        3'd0: begin // SWMR violation on target bank
          @(negedge vif.clk_i);
          vif.sent_bank_swmr_ok_i = ~bmask;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[0] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_SWMR", "Coh-Sentinel caught SWMR violation same cycle");
          cov.sample_sentinel_bk(0, int'(it.sent_bank));
        end
        3'd1: begin // Domain isolation violation
          @(negedge vif.clk_i);
          vif.sent_bank_dom_ok_i = ~bmask;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[1] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_DOM", "Coh-Sentinel caught Domain Isolation violation same cycle");
          cov.sample_sentinel_bk(1, int'(it.sent_bank));
        end
        3'd2: begin // MoXOR-RAS uncorr
          @(negedge vif.clk_i);
          vif.sent_bank_ras_uncorr_i = bmask;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[2] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_RAS", "Coh-Sentinel caught RAS uncorrectable fault same cycle");
          cov.sample_sentinel_bk(2, int'(it.sent_bank));
        end
        3'd3: begin // MSHR bounded-progress watchdog timeout
          @(negedge vif.clk_i);
          vif.sent_wdg_limit_i        = 12'd5;
          vif.sent_bank_mshr_active_i = bmask;
          repeat (5) @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[3] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_WDG", "Coh-Sentinel MSHR watchdog expired & clamped cluster bus");
          cov.sample_sentinel_bk(3, int'(it.sent_bank));
        end
        3'd4: begin // Tag parity error
          @(negedge vif.clk_i);
          vif.sent_bank_tag_parity_err_i = bmask;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[4] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_TAGP", "Coh-Sentinel caught Tag parity error same cycle");
          cov.sample_sentinel_bk(4, int'(it.sent_bank));
        end
        3'd5: begin // PRCT parity error
          @(negedge vif.clk_i);
          vif.sent_bank_prct_parity_err_i = bmask;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.xver_bus_clamp_o &&
                        vif.sent_fault_cause_mask_o[5] && (vif.sent_fault_bank_mask_o == bmask),
                        "SENTINEL_PRCTP", "Coh-Sentinel caught PRCT parity error same cycle");
          cov.sample_sentinel_bk(5, int'(it.sent_bank));
        end
        3'd6: begin // Dual-rail latch SEU -> err_dr_o == 2'b11
          @(negedge vif.clk_i);
          vif.sent_inj_dualrail_seu_i = 1'b1;
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && (vif.sent_err_dr_o == 2'b11) &&
                        vif.sent_fault_cause_mask_o[6],
                        "SENTINEL_RAIL_SEU", "Coh-Sentinel dual-rail SEU asserted err_dr=11 & bus_clamp");
          cov.sample_sentinel_rb(0);
        end
        default: begin // Online BIST fault injection
          @(negedge vif.clk_i);
          vif.sent_inj_fault_en_i  = 1'b1;
          vif.sent_inj_fault_sel_i = 3'(it.sent_bank);
          #1;
          sb.check_cond(vif.sent_fault_o && vif.sent_bus_clamp_o && vif.sent_fault_cause_mask_o[7],
                        "SENTINEL_BIST", "Coh-Sentinel BIST fault clamped bus same cycle");
          cov.sample_sentinel_rb(1);
        end
      endcase

      if (vif.sent_fault_o) faults_detected_cnt++;
      @(posedge vif.clk_i);
      srv.txn_total_cnt++;
      srv.txn_dcls_cnt++;
    endtask
  endclass

  // IEEE 1800.2 UVM Sequence for DCLS / TMR / Peer-Audit / Sentinel Fault Injection
  class seq_dcls_tmr_fault_inject extends uvm_sequence #(dcls_tmr_fault_item);
    dcls_tmr_driver drv;
    int unsigned    items_per_seed;

    function new(
      string          name = "seq_dcls_tmr_fault_inject",
      dcls_tmr_driver d    = null,
      int unsigned    s    = 1,
      int unsigned    n    = 2
    );
      super.new(name, s);
      drv            = d;
      items_per_seed = n;
    endfunction

    virtual task body();
      dcls_tmr_fault_item it;

      for (int unsigned k = 0; k < items_per_seed; k++) begin
        it = new($sformatf("dcls_it_%0d_%0d", seed, k));
        it.seed_id = seed;
        it.do_randomize(m_rng);
        // Ensure full deterministic coverage across all safety modes, skews, cores, banks
        if (k == 0) begin
          int unsigned idx12, idx24;
          idx12             = seed % 12;
          idx24             = seed % 24;
          it.dcls_trans     = 3'(seed % 6);
          it.dcls_fault_ch  = 4'(seed % 10);
          it.tmr_skew_sel   = 2'(idx12 / 4);
          it.tmr_fault_pat  = 2'(idx12 % 4);
          it.audit_bad_core = 3'(idx12 % 6);
          it.audit_dual_grp = 1'(idx12 / 6);
          if ((seed % 26) < 24) begin
            it.sent_cause   = 3'(idx24 / 4);
            it.sent_bank    = 2'(idx24 % 4);
          end else begin
            it.sent_cause   = 3'(6 + ((seed % 26) - 24));
            it.sent_bank    = 2'(seed & 3);
          end
        end
        drv.run_dcls_item(it, m_rng);
        drv.run_xver_item(it, m_rng);
        drv.run_sentinel_item(it);
      end
    endtask
  endclass

endpackage : seq_dcls_tmr_fault_inject_pkg

`default_nettype wire
`endif // SEQ_DCLS_TMR_FAULT_INJECT_SV_
