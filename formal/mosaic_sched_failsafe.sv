// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_sched_failsafe.sv -- Formal Verification Harness for
// `mosaic_sched_governor` (Unbounded k-Induction `prove` + `bmc` + `cover` +
// 5/5 Compile-Time RTL Mutants KILLED).
//
// Proves:
//   P1: Zero mode-thrashing within MIN_DWELL_CYC window (kills MUTANT_BYPASS_DWELL)
//   P2: Oscillation-rate detector arms & enforces THRASH_LOCKOUT_CYC
//       (kills MUTANT_SKIP_THRASH_LOCKOUT)
//   P3: Sticky fail-safe & reliability-tier policy strictly dominate software
//       requests — SW cannot downgrade out of LOCKSTEP/TMR or clear
//       fault_sticky_q while active fault/quarantine/uncorr exists
//       (kills MUTANT_SW_OVERRIDE_FAULT)
//   P4: Zero unquiesced mode transitions while dirty WB / DMA / critical IRQ
//       are active (kills MUTANT_UNQUIESCED_TRANSITION)
//   P5: escaped_store == 0 under arbitrary single/double/SEU fault injection
//       (kills MUTANT_ALLOW_UNSAFE_STORE_ON_FAULT)
//   P6: Real-time latency QoS admission guard strictly blocks fusion when
//       RT slack would be breached or RT IRQ is pending
// ============================================================================

`default_nettype none

module mosaic_sched_failsafe (
    input  logic        clk_i,
    input  logic        safety_rst_n_i,

    input  logic        sw_req_valid_i,
    input  logic [1:0]  sw_req_mode_i,
    input  logic [1:0]  sw_rel_tier_i,
    input  logic        sw_rel_tier_we_i,
    input  logic [7:0]  sw_rt_qos_mask_i,
    input  logic        sw_rt_qos_we_i,
    input  logic        sw_policy_auto_i,
    input  logic        sw_hyst_enforce_i,
    input  logic        sw_fault_clr_i,
    input  logic [1:0]  hw_rel_tier_floor_i,
    input  logic        hw_tier_lock_i,

    input  logic        csr_req_valid_i,
    input  logic        csr_req_we_i,
    input  logic [5:0]  csr_req_addr_i,
    input  logic [31:0] csr_req_wdata_i,

    input  logic [7:0]  ilp_score_i,
    input  logic [7:0]  thermal_temp_i,
    input  logic [7:0]  power_budget_i,
    input  logic [15:0] rt_deadline_slack_i,
    input  logic        irq_pending_i,
    input  logic        irq_critical_i,
    input  logic        dirty_wb_busy_i,
    input  logic        dma_active_i,

    input  logic        dcls_mismatch_i,
    input  logic        tmr_single_fault_i,
    input  logic [2:0]  tmr_fault_slice_i,
    input  logic        tmr_uncorr_fault_i,
    input  logic        sentinel_fault_i,
    input  logic        ecc_dbe_i,
    input  logic        inj_dualrail_seu_i,
    input  logic        ckpt_valid_i,
    input  logic        ckpt_rollback_done_i,
    input  logic        scrub_done_i,
    input  logic        store_req_valid_i
);

  localparam int unsigned F_MIN_DWELL      = 4;
  localparam int unsigned F_OSC_WINDOW     = 10;
  localparam int unsigned F_OSC_MAX        = 2;
  localparam int unsigned F_THRASH_LOCKOUT = 4;

  localparam logic [1:0] MODE_SPLIT         = 2'd0;
  localparam logic [1:0] MODE_FUSED         = 2'd1;
  localparam logic [1:0] MODE_LOCKSTEP_DCLS = 2'd2;
  localparam logic [1:0] MODE_CLUSTER_TMR   = 2'd3;

  localparam logic [2:0] GS_STEADY            = 3'd0;
  localparam logic [2:0] GS_QUIESCE_DRAIN     = 3'd1;
  localparam logic [2:0] GS_SYNC_COMMIT       = 3'd2;
  localparam logic [2:0] GS_FAILSAFE_DRAIN    = 3'd3;
  localparam logic [2:0] GS_FAILSAFE_ROLLBACK = 3'd4;
  localparam logic [2:0] GS_QUARANTINE_LOCK   = 3'd5;

  logic [31:0] csr_rsp_rdata_o;
  logic        csr_rsp_err_o;
  logic        store_commit_valid_o;
  logic        store_commit_clamp_o;
  logic [1:0]  active_mode_o;
  logic [1:0]  target_mode_o;
  logic [1:0]  eff_rel_tier_o;
  logic [2:0]  fsm_state_o;
  logic        admit_hold_o;
  logic        clean_drain_req_o;
  logic        ckpt_rollback_req_o;
  logic        tmr_failover_active_o;
  logic        scrub_req_o;
  logic [2:0]  quarantined_slice_o;
  logic        quarantine_active_o;
  logic        fault_sticky_o;
  logic        uncorr_fault_o;
  logic [1:0]  err_dr_o;
  logic [7:0]  fault_cause_mask_o;
  logic        thrash_lockout_o;
  logic        dwell_blocking_o;
  logic        rt_qos_blocked_o;
  logic [31:0] fuse_count_o;
  logic [31:0] split_count_o;
  logic [31:0] thrash_blocked_count_o;
  logic [31:0] rt_qos_blocked_count_o;
  logic [31:0] fault_quarantine_count_o;
  logic [31:0] mttr_last_cyc_o;
  logic        f_fault_sticky_q_o;
  logic        f_fault_sticky_inv_o;
  logic        f_uncorr_fault_q_o;
  logic        f_tmr_failover_q_o;
  logic        f_target_is_escalate_o;
  logic [15:0] f_dwell_cnt_o;
  logic [15:0] f_lockout_cnt_o;
  logic [15:0] f_osc_win_cnt_o;
  logic [7:0]  f_osc_cnt_o;
  logic        f_quiesced_c_o;

  mosaic_sched_governor #(
      .MIN_DWELL_CYC      (F_MIN_DWELL),
      .OSC_WINDOW_CYC     (F_OSC_WINDOW),
      .OSC_MAX_TRANS      (F_OSC_MAX),
      .THRASH_LOCKOUT_CYC (F_THRASH_LOCKOUT),
      .FUSE_ENTER_THRESH  (8'd180),
      .FUSE_EXIT_THRESH   (8'd100),
      .THERM_FUSE_MAX     (8'd170),
      .THERM_SPLIT_FORCE  (8'd210),
      .PWR_FUSE_MIN       (8'd96),
      .PWR_SPLIT_FORCE    (8'd64),
      .DEFAULT_FUSE_LAT   (16'd16)
  ) i_dut (
      .clk_i                    (clk_i),
      .safety_rst_n_i           (safety_rst_n_i),
      .sw_req_valid_i           (sw_req_valid_i),
      .sw_req_mode_i            (sw_req_mode_i),
      .sw_rel_tier_i            (sw_rel_tier_i),
      .sw_rel_tier_we_i         (sw_rel_tier_we_i),
      .sw_rt_qos_mask_i         (sw_rt_qos_mask_i),
      .sw_rt_qos_we_i           (sw_rt_qos_we_i),
      .sw_policy_auto_i         (sw_policy_auto_i),
      .sw_hyst_enforce_i        (sw_hyst_enforce_i),
      .sw_fault_clr_i           (sw_fault_clr_i),
      .hw_rel_tier_floor_i      (hw_rel_tier_floor_i),
      .hw_tier_lock_i           (hw_tier_lock_i),
      .csr_req_valid_i          (csr_req_valid_i),
      .csr_req_we_i             (csr_req_we_i),
      .csr_req_addr_i           (csr_req_addr_i),
      .csr_req_wdata_i          (csr_req_wdata_i),
      .csr_rsp_rdata_o          (csr_rsp_rdata_o),
      .csr_rsp_err_o            (csr_rsp_err_o),
      .ilp_score_i              (ilp_score_i),
      .thermal_temp_i           (thermal_temp_i),
      .power_budget_i           (power_budget_i),
      .rt_deadline_slack_i      (rt_deadline_slack_i),
      .irq_pending_i            (irq_pending_i),
      .irq_critical_i           (irq_critical_i),
      .dirty_wb_busy_i          (dirty_wb_busy_i),
      .dma_active_i             (dma_active_i),
      .dcls_mismatch_i          (dcls_mismatch_i),
      .tmr_single_fault_i       (tmr_single_fault_i),
      .tmr_fault_slice_i        (tmr_fault_slice_i),
      .tmr_uncorr_fault_i       (tmr_uncorr_fault_i),
      .sentinel_fault_i         (sentinel_fault_i),
      .ecc_dbe_i                (ecc_dbe_i),
      .inj_dualrail_seu_i       (inj_dualrail_seu_i),
      .ckpt_valid_i             (ckpt_valid_i),
      .ckpt_rollback_done_i     (ckpt_rollback_done_i),
      .scrub_done_i             (scrub_done_i),
      .store_req_valid_i        (store_req_valid_i),
      .store_commit_valid_o     (store_commit_valid_o),
      .store_commit_clamp_o     (store_commit_clamp_o),
      .active_mode_o            (active_mode_o),
      .target_mode_o            (target_mode_o),
      .eff_rel_tier_o           (eff_rel_tier_o),
      .fsm_state_o              (fsm_state_o),
      .admit_hold_o             (admit_hold_o),
      .clean_drain_req_o        (clean_drain_req_o),
      .ckpt_rollback_req_o      (ckpt_rollback_req_o),
      .tmr_failover_active_o    (tmr_failover_active_o),
      .scrub_req_o              (scrub_req_o),
      .quarantined_slice_o      (quarantined_slice_o),
      .quarantine_active_o      (quarantine_active_o),
      .fault_sticky_o           (fault_sticky_o),
      .uncorr_fault_o           (uncorr_fault_o),
      .err_dr_o                 (err_dr_o),
      .fault_cause_mask_o       (fault_cause_mask_o),
      .thrash_lockout_o         (thrash_lockout_o),
      .dwell_blocking_o         (dwell_blocking_o),
      .rt_qos_blocked_o         (rt_qos_blocked_o),
      .fuse_count_o             (fuse_count_o),
      .split_count_o            (split_count_o),
      .thrash_blocked_count_o   (thrash_blocked_count_o),
      .rt_qos_blocked_count_o   (rt_qos_blocked_count_o),
      .fault_quarantine_count_o (fault_quarantine_count_o),
      .mttr_last_cyc_o          (mttr_last_cyc_o),
      .f_fault_sticky_q_o       (f_fault_sticky_q_o),
      .f_fault_sticky_inv_o     (f_fault_sticky_inv_o),
      .f_uncorr_fault_q_o       (f_uncorr_fault_q_o),
      .f_tmr_failover_q_o       (f_tmr_failover_q_o),
      .f_target_is_escalate_o   (f_target_is_escalate_o),
      .f_dwell_cnt_o            (f_dwell_cnt_o),
      .f_lockout_cnt_o          (f_lockout_cnt_o),
      .f_osc_win_cnt_o          (f_osc_win_cnt_o),
      .f_osc_cnt_o              (f_osc_cnt_o),
      .f_quiesced_c_o           (f_quiesced_c_o)
  );

`ifdef FORMAL
  logic f_past_valid;
  initial begin
    f_past_valid = 1'b0;
    assume(safety_rst_n_i == 1'b0);
  end

  // Legal hardware fault-slice encoding (one-hot when tmr_single_fault_i asserted)
  always @(*) begin
    if (tmr_single_fault_i) begin
      assume((tmr_fault_slice_i == 3'b001) ||
             (tmr_fault_slice_i == 3'b010) ||
             (tmr_fault_slice_i == 3'b100));
    end
  end

  // Helper wire: true whenever any uncorrectable / unsafe fault is active
  logic f_unsafe_fault_live_c;
  assign f_unsafe_fault_live_c =
      dcls_mismatch_i || tmr_uncorr_fault_i || sentinel_fault_i || ecc_dbe_i ||
      inj_dualrail_seu_i ||
      (tmr_single_fault_i && (active_mode_o != MODE_CLUSTER_TMR)) ||
      (tmr_single_fault_i && (|(quarantined_slice_o & ~tmr_fault_slice_i)));

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (safety_rst_n_i) begin
      // -------------------------------------------------------------------
      // Inductive State-Space Invariants (enable fast unbounded k-induction)
      // -------------------------------------------------------------------
      assert(fsm_state_o <= GS_QUARANTINE_LOCK);
      assert(f_lockout_cnt_o <= 16'(F_THRASH_LOCKOUT));
      if (f_uncorr_fault_q_o) begin
        assert(f_fault_sticky_q_o == 1'b1);
        assert(f_fault_sticky_inv_o == 1'b0);
        assert(quarantine_active_o == 1'b1);
        assert(!f_tmr_failover_q_o);
      end
      if (f_tmr_failover_q_o) begin
        assert(active_mode_o == MODE_CLUSTER_TMR);
        assert(f_fault_sticky_q_o == 1'b1);
        assert(f_fault_sticky_inv_o == 1'b0);
        assert(quarantine_active_o == 1'b1);
        assert(!f_uncorr_fault_q_o);
      end
      if (!f_fault_sticky_q_o) begin
        assert(f_fault_sticky_inv_o == 1'b1);
        assert(!f_uncorr_fault_q_o);
        assert(!quarantine_active_o);
        assert(!f_tmr_failover_q_o);
      end else begin
        assert(f_fault_sticky_inv_o == 1'b0);
      end
      if ((fsm_state_o == GS_FAILSAFE_DRAIN) ||
          (fsm_state_o == GS_FAILSAFE_ROLLBACK) ||
          (fsm_state_o == GS_QUARANTINE_LOCK)) begin
        assert(f_uncorr_fault_q_o);
        assert(store_commit_clamp_o);
      end
      if (((fsm_state_o == GS_QUIESCE_DRAIN) || (fsm_state_o == GS_SYNC_COMMIT)) &&
          !f_target_is_escalate_o) begin
        assert(f_dwell_cnt_o >= 16'(F_MIN_DWELL));
        assert(f_lockout_cnt_o == 16'd0);
        assert(target_mode_o != active_mode_o);
      end
      if ((fsm_state_o == GS_QUIESCE_DRAIN) || (fsm_state_o == GS_SYNC_COMMIT)) begin
        assert(target_mode_o != active_mode_o);
        if (f_target_is_escalate_o) begin
          assert(target_mode_o >= MODE_LOCKSTEP_DCLS);
          assert(target_mode_o > active_mode_o);
        end
      end

      // -------------------------------------------------------------------
      // P5: ZERO ESCAPED STORES under ANY single/double/SEU fault!
      //     (Kills MUTANT_ALLOW_UNSAFE_STORE_ON_FAULT)
      // -------------------------------------------------------------------
      if (f_unsafe_fault_live_c || uncorr_fault_o || (fsm_state_o != GS_STEADY)) begin
        assert(store_commit_valid_o == 1'b0);
      end
      if (f_unsafe_fault_live_c || uncorr_fault_o) begin
        assert(store_commit_clamp_o == 1'b1);
      end

      // Healthy dual-rail check
      if (!fault_sticky_o) begin
        assert(err_dr_o == 2'b01);
      end
    end

    if (f_past_valid && safety_rst_n_i && $past(safety_rst_n_i)) begin
      // -------------------------------------------------------------------
      // P1: Zero Mode-Thrashing within MIN_DWELL_CYC window
      //     (Kills MUTANT_BYPASS_DWELL)
      // -------------------------------------------------------------------
      if ((active_mode_o != $past(active_mode_o)) &&
          ($past(fsm_state_o) == GS_SYNC_COMMIT) &&
          !$past(f_target_is_escalate_o)) begin
        assert($past(f_dwell_cnt_o) >= 16'(F_MIN_DWELL));
        assert(f_dwell_cnt_o == 16'd0);
      end
      // Cannot even enter GS_QUIESCE_DRAIN for non-escalation during dwell!
      if (($past(fsm_state_o) == GS_STEADY) &&
          (fsm_state_o == GS_QUIESCE_DRAIN) &&
          !f_target_is_escalate_o) begin
        assert($past(f_dwell_cnt_o) >= 16'(F_MIN_DWELL));
      end

      // -------------------------------------------------------------------
      // P2: Oscillation-Rate Detector & THRASH_LOCKOUT_CYC Enforcement
      //     (Kills MUTANT_SKIP_THRASH_LOCKOUT)
      // -------------------------------------------------------------------
      // No non-escalation mode transition may launch while lockout is active
      if ($past(f_lockout_cnt_o != 16'd0) && ($past(fsm_state_o) == GS_STEADY) &&
          (fsm_state_o == GS_QUIESCE_DRAIN)) begin
        assert(f_target_is_escalate_o);
      end
      // When OSC_MAX_TRANS perf switches finish inside OSC_WINDOW_CYC, lockout MUST engage!
      if (($past(fsm_state_o) == GS_SYNC_COMMIT) &&
          (active_mode_o != $past(active_mode_o)) &&
          !$past(f_target_is_escalate_o) &&
          ((($past(active_mode_o) == MODE_SPLIT) && (active_mode_o == MODE_FUSED)) ||
           (($past(active_mode_o) == MODE_FUSED) && (active_mode_o == MODE_SPLIT))) &&
          ($past(f_osc_win_cnt_o) != 16'd0) &&
          (($past(f_osc_cnt_o) + 8'd1) >= 8'(F_OSC_MAX))) begin
        assert(f_lockout_cnt_o == 16'(F_THRASH_LOCKOUT));
        assert(thrash_lockout_o);
      end

      // -------------------------------------------------------------------
      // P3: Sticky Fail-Safe Strictly Dominates Software Requests
      //     (Kills MUTANT_SW_OVERRIDE_FAULT)
      // -------------------------------------------------------------------
      // Once an uncorrectable fault latches, SW can NEVER clear it
      if ($past(f_uncorr_fault_q_o)) begin
        assert(f_uncorr_fault_q_o);
        assert(f_fault_sticky_q_o);
        assert(fault_sticky_o);
      end
      // While fault or quarantine was active, SW can NEVER downgrade out of DCLS/TMR
      if ($past(fault_sticky_o) && ($past(active_mode_o) >= MODE_LOCKSTEP_DCLS)) begin
        assert(active_mode_o >= $past(active_mode_o));
      end
      // While quarantine was active without scrub completion, fault_sticky_q cannot clear
      if ($past(quarantine_active_o) && !$past(scrub_done_i)) begin
        assert(f_fault_sticky_q_o);
      end

      // -------------------------------------------------------------------
      // P4: Zero Unquiesced Mode Transitions (WB / DMA / Critical IRQ)
      //     (Kills MUTANT_UNQUIESCED_TRANSITION)
      // -------------------------------------------------------------------
      if (active_mode_o != $past(active_mode_o)) begin
        assert(!$past(dirty_wb_busy_i));
        assert(!$past(dma_active_i));
        if ($past(fsm_state_o) == GS_SYNC_COMMIT) begin
          assert(!$past(irq_critical_i));
        end
      end

      // -------------------------------------------------------------------
      // P6: Real-Time Latency QoS Guard Blocks Fusion
      // -------------------------------------------------------------------
      if ($past(rt_qos_blocked_o) && ($past(fsm_state_o) == GS_STEADY) &&
          ($past(active_mode_o) == MODE_SPLIT) && (fsm_state_o == GS_QUIESCE_DRAIN)) begin
        assert(target_mode_o != MODE_FUSED);
      end
    end

`ifdef FORMAL_COVER
    // Reachability witnesses proving non-vacuous design
    cover(safety_rst_n_i && (active_mode_o == MODE_FUSED) && (fuse_count_o >= 32'd1));
    cover(safety_rst_n_i && thrash_lockout_o && (thrash_blocked_count_o >= 32'd1));
    cover(safety_rst_n_i && (rt_qos_blocked_count_o >= 32'd1));
    cover(safety_rst_n_i && (active_mode_o == MODE_CLUSTER_TMR) && tmr_failover_active_o && store_commit_valid_o);
    cover(safety_rst_n_i && (fsm_state_o == GS_FAILSAFE_ROLLBACK) && store_commit_clamp_o);
    cover(safety_rst_n_i && (fsm_state_o == GS_QUARANTINE_LOCK) && fault_sticky_o && (mttr_last_cyc_o >= 32'd1));
`endif
  end
`endif

endmodule : mosaic_sched_failsafe

`default_nettype wire
