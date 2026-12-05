// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_sched_governor.sv -- Mosaic Anti-Thrash Hardware/Software Fusion-Split
// Scheduler & Fail-Safe Six-Nines Reliability Governor.
//
// Governs Pod / Cluster operating modes:
//   - 2'd0 (MODE_SPLIT)         : Independent cores (high throughput)
//   - 2'd1 (MODE_FUSED)         : Fused 2x-wide execution (high ST IPC)
//   - 2'd2 (MODE_LOCKSTEP_DCLS) : Dual-Core Lockstep fail-safe (99.999% tier)
//   - 2'd3 (MODE_CLUSTER_TMR)   : 3-slice 2-of-3 TMR fail-op  (99.9999% tier)
//
// Architectural Guarantees:
//   1. Anti-Thrash Hysteresis & Dwell Timer:
//        - Minimum residency timer (`MIN_DWELL_CYC`) blocks performance
//          SPLIT <-> FUSED and downgrade transitions until dwell completes.
//        - Dual-threshold ILP (`FUSE_ENTER_THRESH` / `FUSE_EXIT_THRESH`),
//          thermal (`THERM_FUSE_MAX` / `THERM_SPLIT_FORCE`), and power
//          (`PWR_FUSE_MIN` / `PWR_SPLIT_FORCE`) hysteresis deadbands.
//        - Oscillation-rate detector (`OSC_WINDOW_CYC`, `OSC_MAX_TRANS`) arms
//          a damping lockout (`THRASH_LOCKOUT_CYC`) preventing ping-pong storms.
//        - Real-time latency QoS admission guard blocks fusion whenever an
//          active RT class (`sw_rt_qos_mask`) would breach its IRQ/deadline
//          latency budget.
//   2. Fail-Safe Dominance Over Software:
//        - Dual-rail self-checking sticky fault latch (`fault_sticky_q` /
//          `fault_sticky_inv_q`) and reliability-tier policy (`REL_TIER`:
//          0=PERF/99.9%, 1=DCLS/99.999%, 2=TMR_FAIL_OP/99.9999%).
//        - Software CSR/port requests CANNOT downgrade out of LOCKSTEP/TMR
//          or clear `fault_sticky_q` while an active fault, uncorrectable
//          fault, or quarantine exists.
//        - Any uncorrectable / DCLS / sentinel / ECC-DBE / dual-rail fault
//          asserts same-cycle `store_commit_clamp_o = 1` (`escaped_store == 0`),
//          drains dirty WB/DMA cleanly, and triggers deterministic checkpoint
//          rollback or permanent fail-safe quarantine.
//        - In `MODE_CLUSTER_TMR`, a single-slice fault triggers 0-stall 2-of-3
//          voter failover + slice quarantine + background scrub with zero
//          escaped corrupted stores, tracking exact MTTR cycles.
//   3. Clean Quiesce Discipline:
//        - Mode switches NEVER commit while `dirty_wb_busy_i`, `dma_active_i`,
//          or `irq_critical_i` is asserted.
//
// Strictly synthesizable SystemVerilog; zero `$dlatch`/`$mod`/`$div`;
// Clean under Verilator `-Wall`, `slang-tidy`, and Yosys `read_slang`.
//
// Compile-time Negative-Control Mutants (NEVER defined in production builds):
//   - MUTANT_BYPASS_DWELL
//   - MUTANT_SW_OVERRIDE_FAULT
//   - MUTANT_ALLOW_UNSAFE_STORE_ON_FAULT
//   - MUTANT_SKIP_THRASH_LOCKOUT
//   - MUTANT_UNQUIESCED_TRANSITION
// ============================================================================

`ifndef MOSAIC_SCHED_GOVERNOR_SV_
`define MOSAIC_SCHED_GOVERNOR_SV_

`default_nettype none

module mosaic_sched_governor #(
    parameter int unsigned MIN_DWELL_CYC       = 64,
    parameter int unsigned OSC_WINDOW_CYC      = 256,
    parameter int unsigned OSC_MAX_TRANS       = 3,
    parameter int unsigned THRASH_LOCKOUT_CYC  = 256,
    parameter logic [7:0]  FUSE_ENTER_THRESH   = 8'd180,
    parameter logic [7:0]  FUSE_EXIT_THRESH    = 8'd100,
    parameter logic [7:0]  THERM_FUSE_MAX      = 8'd170,
    parameter logic [7:0]  THERM_SPLIT_FORCE   = 8'd210,
    parameter logic [7:0]  PWR_FUSE_MIN        = 8'd96,
    parameter logic [7:0]  PWR_SPLIT_FORCE     = 8'd64,
    parameter logic [15:0] DEFAULT_FUSE_LAT    = 16'd32,
    parameter logic [1:0]  RESET_MODE          = 2'd0
) (
    input  logic        clk_i,
    input  logic        safety_rst_n_i,          // Active-low cold safety reset

    // ------------------------------------ Direct Software Control Interface
    input  logic        sw_req_valid_i,
    input  logic [1:0]  sw_req_mode_i,           // 0=SPLIT, 1=FUSED, 2=DCLS, 3=TMR
    input  logic [1:0]  sw_rel_tier_i,           // 0=PERF, 1=DCLS, 2=TMR_FAIL_OP
    input  logic        sw_rel_tier_we_i,
    input  logic [7:0]  sw_rt_qos_mask_i,
    input  logic        sw_rt_qos_we_i,
    input  logic        sw_policy_auto_i,        // 1=HW hysteresis drives SPLIT<->FUSED
    input  logic        sw_hyst_enforce_i,       // 1=enforce ILP hysteresis on SW fuse req
    input  logic        sw_fault_clr_i,          // Attempt SW clear (blocked on fault/quarantine)
    input  logic [1:0]  hw_rel_tier_floor_i,     // Hardware-enforced minimum reliability tier
    input  logic        hw_tier_lock_i,          // Sticky hardware tier lock

    // ------------------------------------ CSR / MMIO Control & Telemetry Port
    input  logic        csr_req_valid_i,
    input  logic        csr_req_we_i,
    input  logic [5:0]  csr_req_addr_i,
    input  logic [31:0] csr_req_wdata_i,
    output logic [31:0] csr_rsp_rdata_o,
    output logic        csr_rsp_err_o,

    // ------------------------------------ Workload, Thermal, Power & QoS Inputs
    input  logic [7:0]  ilp_score_i,             // Single-thread ILP demand (0..255)
    input  logic [7:0]  thermal_temp_i,          // Die temperature sensor (0..255)
    input  logic [7:0]  power_budget_i,          // Available power headroom (0..255)
    input  logic [15:0] rt_deadline_slack_i,     // Remaining RT IRQ/task slack (cycles)
    input  logic        irq_pending_i,           // Pending real-time interrupt
    input  logic        irq_critical_i,          // Non-preemptible critical IRQ active
    input  logic        dirty_wb_busy_i,         // Dirty WB-L1D / L2 drain busy
    input  logic        dma_active_i,            // Active VirtIO / SoC DMA burst

    // ------------------------------------ Hardware Fault & Recovery Inputs
    input  logic        dcls_mismatch_i,         // DCLS comparator mismatch
    input  logic        tmr_single_fault_i,      // Single-slice TMR disagree (masked by voter)
    input  logic [2:0]  tmr_fault_slice_i,       // One-hot faulty TMR slice
    input  logic        tmr_uncorr_fault_i,      // Double/triple TMR disagreement
    input  logic        sentinel_fault_i,        // Coherence sentinel violation
    input  logic        ecc_dbe_i,               // Uncorrectable SRAM/cache ECC DBE
    input  logic        inj_dualrail_seu_i,      // BIST / fault injection into dual-rail latch
    input  logic        ckpt_valid_i,            // Clean architectural checkpoint available
    input  logic        ckpt_rollback_done_i,    // Checkpoint rollback completion handshake
    input  logic        scrub_done_i,            // TMR slice online scrub completion handshake

    // ------------------------------------ Pre-Publication Store Commit Gate
    input  logic        store_req_valid_i,       // Candidate external store/MMIO write
    output logic        store_commit_valid_o,    // Gated external store commit (0 on unsafe fault!)
    output logic        store_commit_clamp_o,    // Same-cycle store/bus clamp

    // ------------------------------------ Pod / Cluster Control Outputs
    output logic [1:0]  active_mode_o,           // Current active mode
    output logic [1:0]  target_mode_o,           // Pending transition target mode
    output logic [1:0]  eff_rel_tier_o,          // Effective enforced reliability tier
    output logic [2:0]  fsm_state_o,             // Current governor FSM state
    output logic        admit_hold_o,            // Quiesce admission hold to cores
    output logic        clean_drain_req_o,       // Request clean WB/DMA drain
    output logic        ckpt_rollback_req_o,     // Request deterministic checkpoint rollback
    output logic        tmr_failover_active_o,   // 0-stall 2-of-3 TMR voter failover active
    output logic        scrub_req_o,             // Online scrub request for quarantined slice
    output logic [2:0]  quarantined_slice_o,     // Sticky mask of quarantined TMR slice(s)
    output logic        quarantine_active_o,     // Active quarantine / recovery state
    output logic        fault_sticky_o,          // Sticky hardware fault latch
    output logic        uncorr_fault_o,          // Latched uncorrectable fault
    output logic [1:0]  err_dr_o,                // Dual-rail TSC status: 2'b01 healthy
    output logic [7:0]  fault_cause_mask_o,      // Latched fault cause bitmask
    output logic        thrash_lockout_o,        // Anti-thrash lockout currently active
    output logic        dwell_blocking_o,        // Minimum dwell window currently active
    output logic        rt_qos_blocked_o,        // Fusion currently blocked by RT QoS guard

    // ------------------------------------ Telemetry Counters
    output logic [31:0] fuse_count_o,
    output logic [31:0] split_count_o,
    output logic [31:0] thrash_blocked_count_o,
    output logic [31:0] rt_qos_blocked_count_o,
    output logic [31:0] fault_quarantine_count_o,
    output logic [31:0] mttr_last_cyc_o
`ifdef FORMAL
    ,
    output logic        f_fault_sticky_q_o,
    output logic        f_fault_sticky_inv_o,
    output logic        f_uncorr_fault_q_o,
    output logic        f_tmr_failover_q_o,
    output logic        f_target_is_escalate_o,
    output logic [15:0] f_dwell_cnt_o,
    output logic [15:0] f_lockout_cnt_o,
    output logic [15:0] f_osc_win_cnt_o,
    output logic [7:0]  f_osc_cnt_o,
    output logic        f_quiesced_c_o
`endif
);

  // -------------------------------------------------------------------------
  // Mode, Reliability Tier & Governor FSM Encodings
  // -------------------------------------------------------------------------
  localparam logic [1:0] MODE_SPLIT         = 2'd0;
  localparam logic [1:0] MODE_FUSED         = 2'd1;
  localparam logic [1:0] MODE_LOCKSTEP_DCLS = 2'd2;
  localparam logic [1:0] MODE_CLUSTER_TMR   = 2'd3;

  localparam logic [1:0] REL_PERF           = 2'd0; // 99.9%   (3-nines baseline)
  localparam logic [1:0] REL_DCLS           = 2'd1; // 99.999% (5-nines fail-safe)
  localparam logic [1:0] REL_TMR_FAIL_OP    = 2'd2; // 99.9999%(6-nines fail-op)

  typedef enum logic [2:0] {
    GS_STEADY            = 3'd0,
    GS_QUIESCE_DRAIN     = 3'd1,
    GS_SYNC_COMMIT       = 3'd2,
    GS_FAILSAFE_DRAIN    = 3'd3,
    GS_FAILSAFE_ROLLBACK = 3'd4,
    GS_QUARANTINE_LOCK   = 3'd5
  } gov_state_e;

  // -------------------------------------------------------------------------
  // Helper Functions (Pure Combinational, Zero $mod/$div)
  // -------------------------------------------------------------------------
  function automatic logic [1:0] tier_min_mode(input logic [1:0] tier);
    begin
      case (tier)
        REL_PERF:        tier_min_mode = MODE_SPLIT;
        REL_DCLS:        tier_min_mode = MODE_LOCKSTEP_DCLS;
        default:         tier_min_mode = MODE_CLUSTER_TMR; // REL_TMR_FAIL_OP or 2'd3
      endcase
    end
  endfunction

  function automatic logic [1:0] max_u2(input logic [1:0] a, input logic [1:0] b);
    begin
      max_u2 = (a >= b) ? a : b;
    end
  endfunction

  // -------------------------------------------------------------------------
  // Dual-Rail Sticky Fault Latch & Governor State Registers
  // -------------------------------------------------------------------------
  (* keep = "true" *) logic fault_sticky_q;
  (* keep = "true" *) logic fault_sticky_inv_q;

  gov_state_e  state_q;
  logic [1:0]  active_mode_q;
  logic [1:0]  target_mode_q;
  logic        target_is_escalate_q;

  // Software-configured control registers (subject to hardware safety dominance)
  logic [1:0]  sw_req_mode_q;
  logic        sw_req_pend_q;
  logic [1:0]  sw_rel_tier_q;
  logic        tier_lock_q;
  logic [7:0]  rt_qos_mask_q;
  logic [15:0] rt_fuse_lat_q;
  logic        policy_auto_q;
  logic        hyst_enforce_q;

  // Fault & recovery registers
  logic        uncorr_fault_q;
  logic        quarantine_active_q;
  logic        tmr_failover_q;
  logic [2:0]  quarantined_slice_q;
  logic [7:0]  fault_cause_mask_q;

  // Anti-thrash dwell, oscillation-rate window, and lockout timers
  logic [15:0] dwell_cnt_q;
  logic [15:0] osc_win_cnt_q;
  logic [7:0]  osc_cnt_q;
  logic [15:0] thrash_lockout_cnt_q;

  // Telemetry & MTTR registers
  logic [31:0] fuse_count_q;
  logic [31:0] split_count_q;
  logic [31:0] thrash_blocked_cnt_q;
  logic [31:0] rt_qos_blocked_cnt_q;
  logic [31:0] fault_quarantine_cnt_q;
  logic        mttr_active_q;
  logic [31:0] mttr_cur_cyc_q;
  logic [31:0] mttr_last_cyc_q;

  // -------------------------------------------------------------------------
  // Combinational CSR Write Decode & Effective Controls
  // -------------------------------------------------------------------------
  logic        csr_wr_ctrl_c;
  logic        csr_wr_rt_c;
  logic        csr_fault_clr_c;
  logic [1:0]  eff_rel_tier_c;
  logic [1:0]  min_allowed_mode_c;
  logic        dualrail_err_c;
  logic        tmr_masked_ok_c;
  logic        uncorr_live_c;
  logic        any_live_fault_c;
  logic        fault_active_eff_c;
  logic        quiesced_c;
  logic        dwell_blocking_c;
  logic        thrash_lockout_c;
  logic        rt_qos_block_fuse_c;
  logic        thermal_block_fuse_c;
  logic        thermal_force_split_c;
  logic        pwr_block_fuse_c;
  logic        pwr_force_split_c;
  logic        store_clamp_c;

  assign csr_wr_ctrl_c   = csr_req_valid_i && csr_req_we_i && (csr_req_addr_i == 6'h00);
  assign csr_wr_rt_c     = csr_req_valid_i && csr_req_we_i && (csr_req_addr_i == 6'h04);
  assign csr_fault_clr_c = (csr_wr_ctrl_c && csr_req_wdata_i[6]) || sw_fault_clr_i;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0] unused_csr_wdata_hi;
  assign unused_csr_wdata_hi = csr_req_wdata_i[31:24];
  /* verilator lint_on UNUSEDSIGNAL */

  // Dual-rail self-check: strictly healthy iff fault_sticky_q == 0 && fault_sticky_inv_q == 1
  assign dualrail_err_c = (fault_sticky_q == fault_sticky_inv_q) || inj_dualrail_seu_i;

  // Single-slice TMR fault can ONLY be masked when actively running in CLUSTER_TMR
  // with no concurrent uncorrectable/sentinel/ECC/dual-rail fault and no prior quarantine
  // of a DIFFERENT slice (two distinct slices faulty = uncorrectable!).
  logic tmr_second_slice_fault_c;
  assign tmr_second_slice_fault_c =
      tmr_single_fault_i && (|(quarantined_slice_q & ~tmr_fault_slice_i));

  assign uncorr_live_c = dcls_mismatch_i ||
                         tmr_uncorr_fault_i ||
                         sentinel_fault_i ||
                         ecc_dbe_i ||
                         dualrail_err_c ||
                         tmr_second_slice_fault_c ||
                         (tmr_single_fault_i && (active_mode_q != MODE_CLUSTER_TMR));

  assign tmr_masked_ok_c = (active_mode_q == MODE_CLUSTER_TMR) &&
                           tmr_single_fault_i &&
                           !uncorr_live_c &&
                           !uncorr_fault_q;

  assign any_live_fault_c   = uncorr_live_c || tmr_single_fault_i;
  assign fault_active_eff_c = fault_sticky_q || !fault_sticky_inv_q ||
                              uncorr_fault_q || quarantine_active_q || any_live_fault_c;

  // Effective reliability tier: hardware floor & fault dominance strictly bound SW
  logic [1:0] norm_sw_tier_c;
  logic [1:0] norm_hw_tier_c;
  assign norm_sw_tier_c = (sw_rel_tier_q == 2'd3) ? REL_TMR_FAIL_OP : sw_rel_tier_q;
  assign norm_hw_tier_c = (hw_rel_tier_floor_i == 2'd3) ? REL_TMR_FAIL_OP : hw_rel_tier_floor_i;

  always_comb begin : comb_eff_tier
    eff_rel_tier_c = max_u2(norm_sw_tier_c, norm_hw_tier_c);
    if (fault_active_eff_c) begin
      if ((active_mode_q == MODE_CLUSTER_TMR) || tmr_failover_q || tmr_masked_ok_c) begin
        eff_rel_tier_c = REL_TMR_FAIL_OP;
      end else if (eff_rel_tier_c < REL_DCLS) begin
        eff_rel_tier_c = REL_DCLS;
      end
    end
  end

`ifdef MUTANT_SW_OVERRIDE_FAULT
  // Negative-control mutant: lets software bypass hardware tier floor and fault lock!
  assign min_allowed_mode_c = MODE_SPLIT;
`else
  assign min_allowed_mode_c = tier_min_mode(eff_rel_tier_c);
`endif

  // Clean quiesce condition: ZERO dirty WB, ZERO active DMA, ZERO critical IRQ
`ifdef MUTANT_UNQUIESCED_TRANSITION
  // Negative-control mutant: ignores dirty WB / DMA / critical IRQ before switching!
  assign quiesced_c = 1'b1;
`else
  assign quiesced_c = !dirty_wb_busy_i && !dma_active_i && !irq_critical_i;
`endif

  // Anti-thrash dwell & lockout status
`ifdef MUTANT_BYPASS_DWELL
  // Negative-control mutant: skips MIN_DWELL_CYC residency check!
  assign dwell_blocking_c = 1'b0;
`else
  assign dwell_blocking_c = (dwell_cnt_q < 16'(MIN_DWELL_CYC));
`endif

`ifdef MUTANT_SKIP_THRASH_LOCKOUT
  // Negative-control mutant: skips oscillation damping lockout window!
  assign thrash_lockout_c = 1'b0;
`else
  assign thrash_lockout_c = (thrash_lockout_cnt_q != 16'd0);
`endif

  // Real-time latency QoS, thermal & power hysteresis guards
  assign rt_qos_block_fuse_c   = (|rt_qos_mask_q) &&
                                 ((rt_deadline_slack_i < rt_fuse_lat_q) || irq_pending_i);
  assign thermal_block_fuse_c  = (thermal_temp_i > THERM_FUSE_MAX);
  assign thermal_force_split_c = (thermal_temp_i >= THERM_SPLIT_FORCE);
  assign pwr_block_fuse_c      = (power_budget_i < PWR_FUSE_MIN);
  assign pwr_force_split_c     = (power_budget_i <= PWR_SPLIT_FORCE);

  // Same-cycle fail-safe store-commit clamp (`escaped_store == 0`!)
  assign store_clamp_c = uncorr_live_c ||
                         uncorr_fault_q ||
                         dualrail_err_c ||
                         (state_q == GS_FAILSAFE_DRAIN) ||
                         (state_q == GS_FAILSAFE_ROLLBACK) ||
                         (state_q == GS_QUARANTINE_LOCK);

  assign store_commit_clamp_o = store_clamp_c;

`ifdef MUTANT_ALLOW_UNSAFE_STORE_ON_FAULT
  // Negative-control mutant: fails to clamp external store commit on fault!
  assign store_commit_valid_o = store_req_valid_i;
`else
  assign store_commit_valid_o = store_req_valid_i && !store_clamp_c && (state_q == GS_STEADY);
`endif

  // -------------------------------------------------------------------------
  // Mode Decision & Transition Eligibility Logic
  // -------------------------------------------------------------------------
  logic        want_trans_c;
  logic [1:0]  next_target_c;
  logic        next_is_escalate_c;
  logic        blocked_by_thrash_c;
  logic        blocked_by_rt_qos_c;

  always_comb begin : comb_mode_decision
    logic [1:0] cand_mode;
    logic       cand_valid;
    logic       is_safety_upgrade;
    logic       is_perf_toggle;
    logic       is_downgrade;
    logic       hyst_allows_fuse;
    logic       hyst_allows_split;

    want_trans_c        = 1'b0;
    next_target_c       = active_mode_q;
    next_is_escalate_c  = 1'b0;
    blocked_by_thrash_c = 1'b0;
    blocked_by_rt_qos_c = 1'b0;

    cand_valid          = 1'b0;
    cand_mode           = active_mode_q;
    is_safety_upgrade   = 1'b0;
    is_perf_toggle      = 1'b0;
    is_downgrade        = 1'b0;
    hyst_allows_fuse    = (ilp_score_i >= FUSE_ENTER_THRESH) &&
                        !thermal_block_fuse_c && !pwr_block_fuse_c;
    hyst_allows_split = (ilp_score_i <= FUSE_EXIT_THRESH) ||
                        thermal_force_split_c || pwr_force_split_c;

    // Priority 1: Hardware reliability tier floor strictly dominates (immediate upgrade)
    if (active_mode_q < min_allowed_mode_c) begin
      cand_valid = 1'b1;
      cand_mode  = min_allowed_mode_c;
    end else if (sw_req_pend_q) begin
      // Priority 2: Explicit software request (bounded by min_allowed_mode_c)
      cand_valid = 1'b1;
      cand_mode  = (sw_req_mode_q < min_allowed_mode_c) ? min_allowed_mode_c : sw_req_mode_q;
    end else if (policy_auto_q && (min_allowed_mode_c == MODE_SPLIT)) begin
      // Priority 3: Hardware autonomous anti-thrash hysteresis scheduler
      if ((active_mode_q == MODE_SPLIT) && hyst_allows_fuse) begin
        cand_valid = 1'b1;
        cand_mode  = MODE_FUSED;
      end else if ((active_mode_q == MODE_FUSED) && hyst_allows_split) begin
        cand_valid = 1'b1;
        cand_mode  = MODE_SPLIT;
      end
    end else if ((active_mode_q == MODE_FUSED) &&
                 (thermal_force_split_c || pwr_force_split_c)) begin
      // Priority 4: Thermal/power protective de-fusion
      cand_valid = 1'b1;
      cand_mode  = MODE_SPLIT;
    end

    if (cand_valid && (cand_mode != active_mode_q)) begin
      is_safety_upgrade = (cand_mode >= MODE_LOCKSTEP_DCLS) && (cand_mode > active_mode_q);
      is_perf_toggle    = ((active_mode_q == MODE_SPLIT) && (cand_mode == MODE_FUSED)) ||
                          ((active_mode_q == MODE_FUSED) && (cand_mode == MODE_SPLIT));
      is_downgrade      = (cand_mode < active_mode_q) && (active_mode_q >= MODE_LOCKSTEP_DCLS);

      if (is_safety_upgrade) begin
        // Safety escalation to DCLS / TMR is NEVER blocked by dwell or thrash lockout
        want_trans_c       = 1'b1;
        next_target_c      = cand_mode;
        next_is_escalate_c = 1'b1;
      end else if (is_downgrade) begin
        // Downgrade out of LOCKSTEP / TMR blocked by active fault/quarantine OR dwell/lockout
`ifdef MUTANT_SW_OVERRIDE_FAULT
        if (!dwell_blocking_c && !thrash_lockout_c) begin
          want_trans_c  = 1'b1;
          next_target_c = cand_mode;
        end else begin
          blocked_by_thrash_c = 1'b1;
        end
`else
        if (!fault_active_eff_c && (cand_mode >= min_allowed_mode_c)) begin
          if (!dwell_blocking_c && !thrash_lockout_c) begin
            want_trans_c  = 1'b1;
            next_target_c = cand_mode;
          end else begin
            blocked_by_thrash_c = 1'b1;
          end
        end
`endif
      end else if (is_perf_toggle) begin
        // SPLIT <-> FUSED subject to dwell, lockout, thermal/power, RT QoS, and optional hysteresis
        if (cand_mode == MODE_FUSED) begin
          if (rt_qos_block_fuse_c) begin
            blocked_by_rt_qos_c = 1'b1;
          end else if (dwell_blocking_c || thrash_lockout_c) begin
            blocked_by_thrash_c = 1'b1;
          end else if (thermal_block_fuse_c || pwr_block_fuse_c) begin
            blocked_by_thrash_c = 1'b1;
          end else if (hyst_enforce_q && (ilp_score_i < FUSE_ENTER_THRESH)) begin
            blocked_by_thrash_c = 1'b1;
          end else begin
            want_trans_c  = 1'b1;
            next_target_c = MODE_FUSED;
          end
        end else begin
          // FUSED -> SPLIT
          if (dwell_blocking_c || thrash_lockout_c) begin
            blocked_by_thrash_c = 1'b1;
          end else if (hyst_enforce_q && !hyst_allows_split) begin
            blocked_by_thrash_c = 1'b1;
          end else begin
            want_trans_c  = 1'b1;
            next_target_c = MODE_SPLIT;
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Live Fault Cause Encoding
  // -------------------------------------------------------------------------
  logic [7:0] live_cause_c;
  always_comb begin : comb_fault_cause
    live_cause_c    = 8'd0;
    live_cause_c[0] = dcls_mismatch_i;
    live_cause_c[1] = tmr_single_fault_i;
    live_cause_c[2] = tmr_uncorr_fault_i;
    live_cause_c[3] = sentinel_fault_i;
    live_cause_c[4] = ecc_dbe_i;
    live_cause_c[5] = dualrail_err_c;
    live_cause_c[6] = tmr_second_slice_fault_c;
    live_cause_c[7] = (tmr_single_fault_i && (active_mode_q != MODE_CLUSTER_TMR));
  end

  // -------------------------------------------------------------------------
  // Sequential Governor State Machine & Telemetry Counters
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_sched_governor
    if (!safety_rst_n_i) begin
      fault_sticky_q         <= 1'b0;
      fault_sticky_inv_q     <= 1'b1;
      state_q                <= GS_STEADY;
      active_mode_q          <= RESET_MODE;
      target_mode_q          <= RESET_MODE;
      target_is_escalate_q   <= 1'b0;
      sw_req_mode_q          <= MODE_SPLIT;
      sw_req_pend_q          <= 1'b0;
      sw_rel_tier_q          <= REL_PERF;
      tier_lock_q            <= 1'b0;
      rt_qos_mask_q          <= 8'd0;
      rt_fuse_lat_q          <= DEFAULT_FUSE_LAT;
      policy_auto_q          <= 1'b0;
      hyst_enforce_q         <= 1'b0;
      uncorr_fault_q         <= 1'b0;
      quarantine_active_q    <= 1'b0;
      tmr_failover_q         <= 1'b0;
      quarantined_slice_q    <= 3'd0;
      fault_cause_mask_q     <= 8'd0;
      dwell_cnt_q            <= 16'd0;
      osc_win_cnt_q          <= 16'd0;
      osc_cnt_q              <= 8'd0;
      thrash_lockout_cnt_q   <= 16'd0;
      fuse_count_q           <= 32'd0;
      split_count_q          <= 32'd0;
      thrash_blocked_cnt_q   <= 32'd0;
      rt_qos_blocked_cnt_q   <= 32'd0;
      fault_quarantine_cnt_q <= 32'd0;
      mttr_active_q          <= 1'b0;
      mttr_cur_cyc_q         <= 32'd0;
      mttr_last_cyc_q        <= 32'd0;
    end else begin
      // ----------------------------------- 1. Software / CSR Config Updates
      if (hw_tier_lock_i || (csr_wr_ctrl_c && csr_req_wdata_i[7])) begin
        tier_lock_q <= 1'b1;
      end

      if (csr_wr_ctrl_c) begin
        sw_req_mode_q  <= csr_req_wdata_i[1:0];
        sw_req_pend_q  <= 1'b1;
        policy_auto_q  <= csr_req_wdata_i[4];
        hyst_enforce_q <= csr_req_wdata_i[5];
        if (!tier_lock_q && !hw_tier_lock_i) begin
          if (!fault_active_eff_c || (csr_req_wdata_i[3:2] >= sw_rel_tier_q)) begin
            sw_rel_tier_q <= csr_req_wdata_i[3:2];
          end
        end
      end else begin
        policy_auto_q  <= sw_policy_auto_i;
        hyst_enforce_q <= sw_hyst_enforce_i;
        if (sw_req_valid_i) begin
          sw_req_mode_q <= sw_req_mode_i;
          sw_req_pend_q <= 1'b1;
        end
        if (sw_rel_tier_we_i && !tier_lock_q && !hw_tier_lock_i) begin
          if (!fault_active_eff_c || (sw_rel_tier_i >= sw_rel_tier_q)) begin
            sw_rel_tier_q <= sw_rel_tier_i;
          end
        end
      end

      if (csr_wr_rt_c) begin
        rt_qos_mask_q <= csr_req_wdata_i[7:0];
        rt_fuse_lat_q <= csr_req_wdata_i[23:8];
      end else if (sw_rt_qos_we_i) begin
        rt_qos_mask_q <= sw_rt_qos_mask_i;
      end

      // ----------------------------------- 2. Timers (Dwell, Osc Window, Lockout, MTTR)
      if ((state_q == GS_STEADY) && (dwell_cnt_q != 16'hFFFF)) begin
        dwell_cnt_q <= dwell_cnt_q + 16'd1;
      end

      if (osc_win_cnt_q != 16'd0) begin
        if (osc_win_cnt_q == 16'd1) begin
          osc_win_cnt_q <= 16'd0;
          osc_cnt_q     <= 8'd0;
        end else begin
          osc_win_cnt_q <= osc_win_cnt_q - 16'd1;
        end
      end

      if (thrash_lockout_cnt_q != 16'd0) begin
        thrash_lockout_cnt_q <= thrash_lockout_cnt_q - 16'd1;
      end

      if (mttr_active_q && (mttr_cur_cyc_q != 32'hFFFF_FFFF)) begin
        mttr_cur_cyc_q <= mttr_cur_cyc_q + 32'd1;
      end

      // ----------------------------------- 3. Fault Latching & Recovery Dominance
      if (any_live_fault_c) begin
        fault_cause_mask_q <= fault_cause_mask_q | live_cause_c;
      end

      if (uncorr_live_c) begin
        // Uncorrectable / DCLS / Sentinel / ECC-DBE / Dual-Rail SEU:
        // Latch dual-rail fault, clamp stores immediately, force deterministic fail-safe!
        fault_sticky_q      <= 1'b1;
        fault_sticky_inv_q  <= 1'b0;
        uncorr_fault_q      <= 1'b1;
        quarantine_active_q <= 1'b1;
        tmr_failover_q      <= 1'b0;
        if (!uncorr_fault_q) begin
          fault_quarantine_cnt_q <= fault_quarantine_cnt_q + 32'd1;
          mttr_active_q          <= 1'b1;
          mttr_cur_cyc_q         <= 32'd1;
        end
        if ((state_q != GS_FAILSAFE_DRAIN) && (state_q != GS_FAILSAFE_ROLLBACK) &&
            (state_q != GS_QUARANTINE_LOCK)) begin
          state_q              <= GS_FAILSAFE_DRAIN;
          target_mode_q        <= (active_mode_q == MODE_CLUSTER_TMR)
                                  ? MODE_CLUSTER_TMR : MODE_LOCKSTEP_DCLS;
          target_is_escalate_q <= 1'b1;
        end
      end else if (tmr_masked_ok_c) begin
        // 0-stall 2-of-3 TMR masked single-slice fault: stay operational, quarantine slice, scrub!
        fault_sticky_q      <= 1'b1;
        fault_sticky_inv_q  <= 1'b0;
        quarantine_active_q <= 1'b1;
        tmr_failover_q      <= 1'b1;
        quarantined_slice_q <= quarantined_slice_q | tmr_fault_slice_i;
        if ((state_q == GS_QUIESCE_DRAIN) || (state_q == GS_SYNC_COMMIT)) begin
          // Abort any in-flight downgrade out of CLUSTER_TMR immediately on masked fault!
          state_q <= GS_STEADY;
        end
        if (!quarantine_active_q) begin
          fault_quarantine_cnt_q <= fault_quarantine_cnt_q + 32'd1;
          mttr_active_q          <= 1'b1;
          mttr_cur_cyc_q         <= 32'd1;
        end
      end else begin
        // Handle TMR scrub completion (only when NO active or uncorrectable fault)
        if (tmr_failover_q && scrub_done_i && !uncorr_fault_q && !any_live_fault_c) begin
          quarantine_active_q <= 1'b0;
          tmr_failover_q      <= 1'b0;
          quarantined_slice_q <= 3'd0;
          if (mttr_active_q) begin
            mttr_last_cyc_q <= mttr_cur_cyc_q;
            mttr_active_q   <= 1'b0;
          end
        end

        // Software clear request for sticky fault latch:
        // STRICTLY FORBIDDEN while any fault, quarantine, or uncorrectable fault exists!
`ifdef MUTANT_SW_OVERRIDE_FAULT
        if (csr_fault_clr_c) begin
          fault_sticky_q      <= 1'b0;
          fault_sticky_inv_q  <= 1'b1;
          uncorr_fault_q      <= 1'b0;
          quarantine_active_q <= 1'b0;
        end
`else
        if (csr_fault_clr_c && !uncorr_fault_q && !quarantine_active_q &&
            !any_live_fault_c && !tmr_failover_q) begin
          fault_sticky_q     <= 1'b0;
          fault_sticky_inv_q <= 1'b1;
        end
`endif

        // --------------------------------- 4. Main Governor Transition FSM
        case (state_q)
          GS_STEADY: begin
            if (blocked_by_rt_qos_c) begin
              rt_qos_blocked_cnt_q <= rt_qos_blocked_cnt_q + 32'd1;
              sw_req_pend_q        <= 1'b0;
            end else if (blocked_by_thrash_c) begin
              thrash_blocked_cnt_q <= thrash_blocked_cnt_q + 32'd1;
              sw_req_pend_q        <= 1'b0;
            end else if (want_trans_c) begin
              target_mode_q        <= next_target_c;
              target_is_escalate_q <= next_is_escalate_c;
              sw_req_pend_q        <= 1'b0;
              state_q              <= GS_QUIESCE_DRAIN;
            end else if (sw_req_pend_q) begin
              // No-op or policy-clamped SW request absorbed cleanly
              sw_req_pend_q <= 1'b0;
            end
          end

          GS_QUIESCE_DRAIN: begin
            // Abort if policy floor rose above target_mode_q while draining
`ifndef MUTANT_SW_OVERRIDE_FAULT
            if ((target_mode_q < min_allowed_mode_c) ||
                (fault_active_eff_c && (target_mode_q < active_mode_q))) begin
              state_q <= GS_STEADY;
            end else
`endif
            // Strictly wait for clean quiesce before changing active_mode_q!
            if (quiesced_c) begin
              state_q <= GS_SYNC_COMMIT;
            end
          end

          GS_SYNC_COMMIT: begin
`ifndef MUTANT_SW_OVERRIDE_FAULT
            if ((target_mode_q < min_allowed_mode_c) ||
                (fault_active_eff_c && (target_mode_q < active_mode_q))) begin
              state_q <= GS_STEADY;
            end else
`endif
            // Double-check quiesce right at commit boundary (kills race if DMA/WB/IRQ reasserted)
            if (quiesced_c) begin
              logic was_perf_trans;
              was_perf_trans = ((active_mode_q == MODE_SPLIT) && (target_mode_q == MODE_FUSED)) ||
                               ((active_mode_q == MODE_FUSED) && (target_mode_q == MODE_SPLIT));
              active_mode_q <= target_mode_q;
              dwell_cnt_q   <= 16'd0;
              if (target_mode_q == MODE_FUSED) begin
                fuse_count_q <= fuse_count_q + 32'd1;
              end else if (target_mode_q == MODE_SPLIT) begin
                split_count_q <= split_count_q + 32'd1;
              end

              // Update oscillation-rate detector on non-escalation SPLIT<->FUSED switches
              if (was_perf_trans && !target_is_escalate_q) begin
                logic [7:0] nxt_osc;
                nxt_osc       = (osc_win_cnt_q == 16'd0) ? 8'd1 : (osc_cnt_q + 8'd1);
                osc_cnt_q     <= nxt_osc;
                osc_win_cnt_q <= 16'(OSC_WINDOW_CYC);
`ifndef MUTANT_SKIP_THRASH_LOCKOUT
                if (nxt_osc >= 8'(OSC_MAX_TRANS)) begin
                  thrash_lockout_cnt_q <= 16'(THRASH_LOCKOUT_CYC);
                  osc_cnt_q            <= 8'd0;
                  osc_win_cnt_q        <= 16'd0;
                end
`endif
              end
              state_q <= GS_STEADY;
            end else begin
              // Busy reasserted before commit: hold in quiesce drain cleanly
              state_q <= GS_QUIESCE_DRAIN;
            end
          end

          GS_FAILSAFE_DRAIN: begin
            // Stores are clamped; drain all dirty WB & DMA before rollback or quarantine
            if (!dirty_wb_busy_i && !dma_active_i) begin
              // Escalate mode safely once quiesced
              if (active_mode_q < MODE_LOCKSTEP_DCLS) begin
                active_mode_q <= MODE_LOCKSTEP_DCLS;
              end
              if (ckpt_valid_i && !dualrail_err_c && !sentinel_fault_i && !ecc_dbe_i &&
                  !fault_cause_mask_q[5] && !fault_cause_mask_q[3] && !fault_cause_mask_q[4]) begin
                state_q <= GS_FAILSAFE_ROLLBACK;
              end else begin
                state_q <= GS_QUARANTINE_LOCK;
                if (mttr_active_q) begin
                  mttr_last_cyc_q <= mttr_cur_cyc_q;
                  mttr_active_q   <= 1'b0;
                end
              end
            end
          end

          GS_FAILSAFE_ROLLBACK: begin
            // Deterministic checkpoint rollback with stores clamped
            if (ckpt_rollback_done_i) begin
              if (mttr_active_q) begin
                mttr_last_cyc_q <= mttr_cur_cyc_q;
                mttr_active_q   <= 1'b0;
              end
              // Remain in clamped quarantine lock if dual-rail/uncorr fault stays sticky
              state_q <= GS_QUARANTINE_LOCK;
            end
          end

          GS_QUARANTINE_LOCK: begin
            // Permanent fail-safe quarantine until cold safety_rst_n_i
            state_q <= GS_QUARANTINE_LOCK;
          end

          default: begin
            state_q <= GS_QUARANTINE_LOCK;
          end
        endcase
      end
    end
  end

  // -------------------------------------------------------------------------
  // Combinational CSR Readback
  // -------------------------------------------------------------------------
  always_comb begin : comb_csr_read
    csr_rsp_rdata_o = 32'd0;
    csr_rsp_err_o   = 1'b0;
    if (csr_req_valid_i && !csr_req_we_i) begin
      case (csr_req_addr_i)
        6'h00: csr_rsp_rdata_o = {24'd0, tier_lock_q, 1'b0, hyst_enforce_q, policy_auto_q,
                                  sw_rel_tier_q, sw_req_mode_q};
        6'h04: csr_rsp_rdata_o = {8'd0, rt_fuse_lat_q, rt_qos_mask_q};
        6'h08: csr_rsp_rdata_o = {8'd0, fault_cause_mask_q,
                                  fault_sticky_q, fault_sticky_inv_q,
                                  tmr_failover_q, dwell_blocking_c, thrash_lockout_c,
                                  store_clamp_c, quarantine_active_q, uncorr_fault_q,
                                  fault_sticky_q, state_q, eff_rel_tier_c, active_mode_q};
        6'h0C: csr_rsp_rdata_o = fuse_count_q;
        6'h10: csr_rsp_rdata_o = split_count_q;
        6'h14: csr_rsp_rdata_o = thrash_blocked_cnt_q;
        6'h18: csr_rsp_rdata_o = fault_quarantine_cnt_q;
        6'h1C: csr_rsp_rdata_o = mttr_last_cyc_q;
        6'h20: csr_rsp_rdata_o = rt_qos_blocked_cnt_q;
        6'h24: csr_rsp_rdata_o = {thrash_lockout_cnt_q, dwell_cnt_q};
        default: csr_rsp_err_o = 1'b1;
      endcase
    end
  end

  // -------------------------------------------------------------------------
  // Output Assignments
  // -------------------------------------------------------------------------
  assign active_mode_o            = active_mode_q;
  assign target_mode_o            = target_mode_q;
  assign eff_rel_tier_o           = eff_rel_tier_c;
  assign fsm_state_o              = state_q;
  assign admit_hold_o             = (state_q != GS_STEADY) || uncorr_live_c;
  assign clean_drain_req_o        = (state_q == GS_QUIESCE_DRAIN) || (state_q == GS_FAILSAFE_DRAIN);
  assign ckpt_rollback_req_o      = (state_q == GS_FAILSAFE_ROLLBACK);
  assign tmr_failover_active_o    = tmr_failover_q || tmr_masked_ok_c;
  assign scrub_req_o              = tmr_failover_q || tmr_masked_ok_c;
  assign quarantined_slice_o      = quarantined_slice_q;
  assign quarantine_active_o      = quarantine_active_q;
  assign fault_sticky_o           = fault_sticky_q || !fault_sticky_inv_q || any_live_fault_c;
  assign uncorr_fault_o           = uncorr_fault_q || uncorr_live_c;
  assign err_dr_o                 = (dualrail_err_c || uncorr_live_c)
                                    ? 2'b11 : {fault_sticky_q, fault_sticky_inv_q};
  assign fault_cause_mask_o       = fault_cause_mask_q;
  assign thrash_lockout_o         = thrash_lockout_c;
  assign dwell_blocking_o         = dwell_blocking_c;
  assign rt_qos_blocked_o         = rt_qos_block_fuse_c;

  assign fuse_count_o             = fuse_count_q;
  assign split_count_o            = split_count_q;
  assign thrash_blocked_count_o   = thrash_blocked_cnt_q;
  assign rt_qos_blocked_count_o   = rt_qos_blocked_cnt_q;
  assign fault_quarantine_count_o = fault_quarantine_cnt_q;
  assign mttr_last_cyc_o          = mttr_last_cyc_q;

`ifdef FORMAL
  assign f_fault_sticky_q_o       = fault_sticky_q;
  assign f_fault_sticky_inv_o     = fault_sticky_inv_q;
  assign f_uncorr_fault_q_o       = uncorr_fault_q;
  assign f_tmr_failover_q_o       = tmr_failover_q;
  assign f_target_is_escalate_o   = target_is_escalate_q;
  assign f_dwell_cnt_o            = dwell_cnt_q;
  assign f_lockout_cnt_o          = thrash_lockout_cnt_q;
  assign f_osc_win_cnt_o          = osc_win_cnt_q;
  assign f_osc_cnt_o              = osc_cnt_q;
  assign f_quiesced_c_o           = quiesced_c;
`endif

endmodule : mosaic_sched_governor

`default_nettype wire
`endif // MOSAIC_SCHED_GOVERNOR_SV_
