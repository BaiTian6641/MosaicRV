// SPDX-License-Identifier: Apache-2.0
// MosaicRV — VX-04: Bounded Bottleneck Controller, Safe Drain & Hysteresis.
//
// Trace-accounted PMU sampler + 7-phase classifier (THROUGHPUT, FRONTEND,
// BRANCH, DEPENDENCY, MEMORY, COMPUTE, VECTOR) with configurable enter/exit
// hysteresis, consecutive confidence windows, minimum dwell, cooldown,
// max switch cap, and manual override.
//
// Enforces:
//   - Hard absent-L2 masking (!l2_present_i -> l2_miss masked to 0)
//   - Unwired-counter safety (!pmu_wired_mask_i -> freeze conservative baseline)
//   - Legal mode budget table with demand_reserve_o >= MIN_DEMAND_RESERVE always
//   - Safe transition FSM: IDLE -> STOP_ADMIT -> DRAIN -> ACK -> PUBLISH -> COOLDOWN
//     waiting for ALL obligations (iq, fu, vrf, tok, shadow) before advancing
//     ctrl_gen_o, and aborting cleanly on drain_timeout or irq_abort_i.

`default_nettype none
`resetall

module mosaic_bottleneck_ctrl #(
    parameter int unsigned CONF_WIN           = 2,
    parameter int unsigned MIN_DWELL          = 16,
    parameter int unsigned COOLDOWN           = 8,
    parameter int unsigned DRAIN_TIMEOUT      = 32,
    parameter int unsigned MAX_SWITCH_CAP     = 8,
    parameter int unsigned SWITCH_EPOCH_CYC   = 256,
    parameter logic [3:0]  MIN_DEMAND_RESERVE = 4'd2,
    parameter logic [3:0]  TOTAL_MSHR_BUDGET  = 4'd8,
    parameter logic [3:0]  TOTAL_LANES        = 4'd8
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Policy & manual configuration
    input  logic        adaptive_en_i,
    input  logic        manual_en_i,
    input  logic [2:0]  manual_mode_i,
    input  logic        switch_cap_reset_i,
    input  logic [15:0] window_cycles_i,
    input  logic [7:0]  enter_thresh_pct_i,
    input  logic [7:0]  exit_thresh_pct_i,
    input  logic [7:0]  hyst_margin_pct_i,

    // Hardware PMU wiring & capability presence
    input  logic [7:0]  pmu_wired_mask_i,   // [0]=fe,[1]=br,[2]=dep,[3]=l1,[4]=l2,[5]=mshr,[6]=comp,[7]=vec
    input  logic        l2_present_i,

    // Real per-cycle PMU event increments
    input  logic [3:0]  pmu_fe_stall_i,
    input  logic [3:0]  pmu_br_recover_i,
    input  logic [3:0]  pmu_dep_stall_i,
    input  logic [3:0]  pmu_l1_miss_i,
    input  logic [3:0]  pmu_l2_miss_i,
    input  logic [3:0]  pmu_mshr_stall_i,
    input  logic [3:0]  pmu_compute_busy_i,
    input  logic [3:0]  pmu_vec_active_i,

    // Safe transition drain obligations, ACK, and IRQ abort
    input  logic        iq_drained_i,
    input  logic        fu_drained_i,
    input  logic        vrf_drained_i,
    input  logic        tok_drained_i,
    input  logic        shadow_drained_i,
    input  logic        ack_valid_i,
    input  logic        irq_abort_i,

    // Mode, FSM & generation outputs
    output logic [2:0]  active_mode_o,
    output logic [2:0]  pending_mode_o,
    output logic [2:0]  classified_phase_o,
    output logic [2:0]  fsm_state_o,
    output logic [7:0]  ctrl_gen_o,
    output logic        stop_admit_o,
    output logic        ack_req_o,
    output logic        publish_o,
    output logic        abort_pulse_o,
    output logic        last_aborted_o,

    // Legal resource allocation budget table
    output logic [1:0]  lt_bias_o,          // 0=balanced, 1=L-path, 2=T-path
    output logic [3:0]  mpp_budget_o,
    output logic [3:0]  shadow_lane_cap_o,
    output logic [3:0]  vec_lane_quota_o,
    output logic [3:0]  demand_reserve_o,

    // Sampler, hysteresis & telemetry outputs
    output logic        pmu_valid_o,
    output logic        baseline_frozen_o,
    output logic        l2_eff_used_o,
    output logic [7:0]  conf_cnt_o,
    output logic [15:0] dwell_cnt_o,
    output logic [15:0] cooldown_cnt_o,
    output logic        switch_capped_o,
    output logic        mode_illegal_o,
    output logic [31:0] o_window_ctr_o,
    output logic [31:0] o_switch_ctr_o,
    output logic [31:0] o_abort_ctr_o,
    output logic [31:0] o_timeout_abort_ctr_o
);

  // 7 Bottleneck Phases
  localparam logic [2:0] PHASE_THROUGHPUT = 3'd0;
  localparam logic [2:0] PHASE_FRONTEND   = 3'd1;
  localparam logic [2:0] PHASE_BRANCH     = 3'd2;
  localparam logic [2:0] PHASE_DEPENDENCY = 3'd3;
  localparam logic [2:0] PHASE_MEMORY     = 3'd4;
  localparam logic [2:0] PHASE_COMPUTE    = 3'd5;
  localparam logic [2:0] PHASE_VECTOR     = 3'd6;

  // Transition FSM states
  localparam logic [2:0] FSM_IDLE       = 3'd0;
  localparam logic [2:0] FSM_STOP_ADMIT = 3'd1;
  localparam logic [2:0] FSM_DRAIN      = 3'd2;
  localparam logic [2:0] FSM_ACK        = 3'd3;
  localparam logic [2:0] FSM_PUBLISH    = 3'd4;
  localparam logic [2:0] FSM_COOLDOWN   = 3'd5;

  // Required PMU signals: bits {7,6,5,3,2,1,0}; bit 4 (L2) required iff l2_present_i
  localparam logic [7:0] REQ_BASE_PMU_MASK = 8'b1110_1111;

  // Registered state
  logic [2:0]  active_mode_q;
  logic [2:0]  pending_mode_q;
  logic [2:0]  classified_phase_q;
  logic [2:0]  fsm_q;
  logic [7:0]  ctrl_gen_q;
  logic        abort_pulse_q;
  logic        last_aborted_q;

  logic [15:0] win_cyc_q;
  logic [19:0] acc_fe_q;
  logic [19:0] acc_br_q;
  logic [19:0] acc_dep_q;
  logic [19:0] acc_l1_q;
  logic [19:0] acc_l2_q;
  logic [19:0] acc_mshr_q;
  logic [19:0] acc_comp_q;
  logic [19:0] acc_vec_q;

  logic [2:0]  cand_phase_q;
  logic [7:0]  conf_cnt_q;
  logic [15:0] dwell_cnt_q;
  logic [15:0] cooldown_cnt_q;
  logic [15:0] drain_timer_q;
  logic [15:0] epoch_cyc_q;
  logic [15:0] switch_in_epoch_q;

  logic [31:0] window_ctr_q;
  logic [31:0] switch_ctr_q;
  logic [31:0] abort_ctr_q;
  logic [31:0] timeout_abort_ctr_q;

  // Combinational wires
  logic [15:0] win_len_c;
  logic        win_tick_c;
  logic        pmu_all_wired_c;
  logic        l2_eff_used_c;
  logic [3:0]  l2_miss_eff_c;

  logic [19:0] next_acc_fe_c;
  logic [19:0] next_acc_br_c;
  logic [19:0] next_acc_dep_c;
  logic [19:0] next_acc_l1_c;
  logic [19:0] next_acc_l2_c;
  logic [19:0] next_acc_mshr_c;
  logic [19:0] next_acc_comp_c;
  logic [19:0] next_acc_vec_c;
  logic [19:0] next_acc_mem_c;

  logic [27:0] score_c [0:6];
  logic [27:0] enter_limit_c;
  logic [27:0] exit_limit_c;
  logic [27:0] hyst_margin_c;
  logic [27:0] best_non0_score_c;
  logic [2:0]  best_non0_phase_c;
  logic [27:0] cur_score_c;
  logic [2:0]  win_classified_c;

  logic        dwell_ok_c;
  logic        switch_capped_c;
  logic        manual_legal_c;
  logic        all_drained_c;
  logic        baseline_frozen_c;

  logic        want_switch_c;
  logic [2:0]  target_mode_c;

  // Budget table intermediates
  logic [1:0]  tbl_lt_bias_c;
  logic [3:0]  tbl_mpp_c;
  logic [3:0]  tbl_shadow_cap_c;
  logic [3:0]  tbl_vec_quota_c;
  logic [3:0]  tbl_reserve_c;

  always_comb begin : comb_pmu_and_classify
    win_len_c = (window_cycles_i == 16'd0) ? 16'd16 : window_cycles_i;
    win_tick_c = (win_cyc_q + 16'd1 >= win_len_c);

`ifdef MOSAIC_BCTRL_MUTANT_UNWIRED_CTR
    // Mutant: ignores pmu_wired_mask_i and l2_present_i
    pmu_all_wired_c   = 1'b1;
    l2_eff_used_c     = 1'b1;
    l2_miss_eff_c     = pmu_l2_miss_i;
    baseline_frozen_c = 1'b0;
`else
    pmu_all_wired_c   = ((pmu_wired_mask_i & REQ_BASE_PMU_MASK) == REQ_BASE_PMU_MASK) &&
                        (!l2_present_i || pmu_wired_mask_i[4]);
    l2_eff_used_c     = l2_present_i && pmu_wired_mask_i[4];
    l2_miss_eff_c     = l2_eff_used_c ? pmu_l2_miss_i : 4'd0;
    baseline_frozen_c = !manual_en_i && adaptive_en_i && !pmu_all_wired_c;
`endif

    next_acc_fe_c   = acc_fe_q   + {16'd0, pmu_fe_stall_i};
    next_acc_br_c   = acc_br_q   + {16'd0, pmu_br_recover_i};
    next_acc_dep_c  = acc_dep_q  + {16'd0, pmu_dep_stall_i};
    next_acc_l1_c   = acc_l1_q   + {16'd0, pmu_l1_miss_i};
    next_acc_l2_c   = acc_l2_q   + {16'd0, l2_miss_eff_c};
    next_acc_mshr_c = acc_mshr_q + {16'd0, pmu_mshr_stall_i};
    next_acc_comp_c = acc_comp_q + {16'd0, pmu_compute_busy_i};
    next_acc_vec_c  = acc_vec_q  + {16'd0, pmu_vec_active_i};
    next_acc_mem_c  = next_acc_l1_c + next_acc_l2_c + next_acc_mshr_c;

    // Cross-multiplied scores: acc * 100 vs pct * win_len_c
    score_c[0] = 28'd0;
    score_c[1] = {8'd0, next_acc_fe_c}   * 28'd100;
    score_c[2] = {8'd0, next_acc_br_c}   * 28'd100;
    score_c[3] = {8'd0, next_acc_dep_c}  * 28'd100;
    score_c[4] = {8'd0, next_acc_mem_c}  * 28'd100;
    score_c[5] = {8'd0, next_acc_comp_c} * 28'd100;
    score_c[6] = {8'd0, next_acc_vec_c}  * 28'd100;

    enter_limit_c = {20'd0, enter_thresh_pct_i} * {12'd0, win_len_c};
    exit_limit_c  = {20'd0, exit_thresh_pct_i}  * {12'd0, win_len_c};
    hyst_margin_c = {20'd0, hyst_margin_pct_i}  * {12'd0, win_len_c};

    best_non0_score_c = 28'd0;
    best_non0_phase_c = PHASE_THROUGHPUT;
    for (int unsigned p = 1; p <= 6; p = p + 1) begin
      if (score_c[p] > best_non0_score_c) begin
        best_non0_score_c = score_c[p];
        best_non0_phase_c = p[2:0];
      end
    end

    cur_score_c = (active_mode_q <= 3'd6) ? score_c[active_mode_q] : 28'd0;

    win_classified_c = PHASE_THROUGHPUT;
    if (!pmu_all_wired_c) begin
      win_classified_c = PHASE_THROUGHPUT;
    end else if (active_mode_q == PHASE_THROUGHPUT) begin
      if (best_non0_score_c >= enter_limit_c) begin
        win_classified_c = best_non0_phase_c;
      end else begin
        win_classified_c = PHASE_THROUGHPUT;
      end
    end else begin
      // Active non-baseline phase: apply exit hysteresis & inter-phase margin
      if (cur_score_c >= exit_limit_c) begin
        if ((best_non0_phase_c != active_mode_q) &&
            (best_non0_score_c >= enter_limit_c) &&
            (best_non0_score_c >= (cur_score_c + hyst_margin_c))) begin
          win_classified_c = best_non0_phase_c;
        end else begin
          win_classified_c = active_mode_q;
        end
      end else begin
        if (best_non0_score_c >= enter_limit_c) begin
          win_classified_c = best_non0_phase_c;
        end else begin
          win_classified_c = PHASE_THROUGHPUT;
        end
      end
    end
  end

  always_comb begin : comb_policy_and_fsm
`ifdef MOSAIC_BCTRL_MUTANT_NO_COOLDOWN
    dwell_ok_c = 1'b1;
`else
    dwell_ok_c = (dwell_cnt_q >= 16'(MIN_DWELL));
`endif

    switch_capped_c = (switch_in_epoch_q >= 16'(MAX_SWITCH_CAP));
    manual_legal_c  = (manual_mode_i <= 3'd6);

`ifdef MOSAIC_BCTRL_MUTANT_EARLY_PUBLISH
    // Mutant: ignores tok_drained_i and shadow_drained_i
    all_drained_c = iq_drained_i && fu_drained_i && vrf_drained_i;
`else
    all_drained_c = iq_drained_i && fu_drained_i && vrf_drained_i &&
                    tok_drained_i && shadow_drained_i;
`endif

    want_switch_c = 1'b0;
    target_mode_c = active_mode_q;

    if (fsm_q == FSM_IDLE && !irq_abort_i) begin
      if (manual_en_i) begin
        if (manual_legal_c && (manual_mode_i != active_mode_q)) begin
          want_switch_c = 1'b1;
          target_mode_c = manual_mode_i;
        end
      end else if (adaptive_en_i) begin
        if (!pmu_all_wired_c) begin
          // Unwired PMU: freeze conservative baseline (return to THROUGHPUT if away)
          if (active_mode_q != PHASE_THROUGHPUT) begin
            want_switch_c = 1'b1;
            target_mode_c = PHASE_THROUGHPUT;
          end
        end else if (!switch_capped_c && dwell_ok_c &&
                     (conf_cnt_q >= 8'(CONF_WIN)) &&
                     (cand_phase_q != active_mode_q)) begin
          want_switch_c = 1'b1;
          target_mode_c = cand_phase_q;
        end
      end
    end
  end

  // Legal Mode Budget Table
  always_comb begin : comb_budget_table
    tbl_lt_bias_c    = 2'd0;
    tbl_mpp_c        = 4'd4;
    tbl_shadow_cap_c = 4'd2;
    tbl_vec_quota_c  = 4'd4;
    tbl_reserve_c    = 4'd4;

    unique case (active_mode_q)
      PHASE_THROUGHPUT: begin
        tbl_lt_bias_c    = 2'd0;
        tbl_mpp_c        = 4'd4;
        tbl_shadow_cap_c = 4'd2;
        tbl_vec_quota_c  = 4'd4;
        tbl_reserve_c    = 4'd4;
      end
      PHASE_FRONTEND: begin
        tbl_lt_bias_c    = 2'd2;
        tbl_mpp_c        = 4'd5;
        tbl_shadow_cap_c = 4'd2;
        tbl_vec_quota_c  = 4'd2;
        tbl_reserve_c    = 4'd3;
      end
      PHASE_BRANCH: begin
        tbl_lt_bias_c    = 2'd2;
        tbl_mpp_c        = 4'd2;
        tbl_shadow_cap_c = 4'd1;
        tbl_vec_quota_c  = 4'd2;
        tbl_reserve_c    = 4'd6;
      end
      PHASE_DEPENDENCY: begin
        tbl_lt_bias_c    = 2'd1;
        tbl_mpp_c        = 4'd6;
        tbl_shadow_cap_c = 4'd4;
        tbl_vec_quota_c  = 4'd2;
        tbl_reserve_c    = 4'd2;
      end
      PHASE_MEMORY: begin
        tbl_lt_bias_c    = 2'd1;
        tbl_mpp_c        = 4'd6;
        tbl_shadow_cap_c = 4'd4;
        tbl_vec_quota_c  = 4'd2;
        tbl_reserve_c    = 4'd2;
      end
      PHASE_COMPUTE: begin
        tbl_lt_bias_c    = 2'd0;
        tbl_mpp_c        = 4'd3;
        tbl_shadow_cap_c = 4'd2;
        tbl_vec_quota_c  = 4'd4;
        tbl_reserve_c    = 4'd5;
      end
      PHASE_VECTOR: begin
        tbl_lt_bias_c    = 2'd1;
        tbl_mpp_c        = 4'd4;
        tbl_shadow_cap_c = 4'd2;
        tbl_vec_quota_c  = TOTAL_LANES;
        tbl_reserve_c    = 4'd4;
      end
      default: begin
        tbl_lt_bias_c    = 2'd0;
        tbl_mpp_c        = 4'd4;
        tbl_shadow_cap_c = 4'd2;
        tbl_vec_quota_c  = 4'd4;
        tbl_reserve_c    = 4'd4;
      end
    endcase

    // Enforce hard demand_reserve >= MIN_DEMAND_RESERVE and legal budget bounds
    if (tbl_reserve_c < MIN_DEMAND_RESERVE) begin
      tbl_reserve_c = MIN_DEMAND_RESERVE;
    end
    if (tbl_reserve_c > TOTAL_MSHR_BUDGET) begin
      tbl_reserve_c = TOTAL_MSHR_BUDGET;
    end
    if (tbl_mpp_c > (TOTAL_MSHR_BUDGET - tbl_reserve_c)) begin
      tbl_mpp_c = TOTAL_MSHR_BUDGET - tbl_reserve_c;
    end
    if (tbl_vec_quota_c > TOTAL_LANES) begin
      tbl_vec_quota_c = TOTAL_LANES;
    end
    if (tbl_shadow_cap_c > TOTAL_LANES) begin
      tbl_shadow_cap_c = TOTAL_LANES;
    end
  end

  // Outputs
  assign active_mode_o        = active_mode_q;
  assign pending_mode_o       = pending_mode_q;
  assign classified_phase_o   = classified_phase_q;
  assign fsm_state_o          = fsm_q;
  assign ctrl_gen_o           = ctrl_gen_q;
  assign stop_admit_o         = (fsm_q == FSM_STOP_ADMIT) || (fsm_q == FSM_DRAIN) || (fsm_q == FSM_ACK);
  assign ack_req_o            = (fsm_q == FSM_ACK);
  assign publish_o            = (fsm_q == FSM_PUBLISH);
  assign abort_pulse_o        = abort_pulse_q;
  assign last_aborted_o       = last_aborted_q;

  assign lt_bias_o            = tbl_lt_bias_c;
  assign mpp_budget_o         = tbl_mpp_c;
  assign shadow_lane_cap_o    = tbl_shadow_cap_c;
  assign vec_lane_quota_o     = tbl_vec_quota_c;
  assign demand_reserve_o     = tbl_reserve_c;

  assign pmu_valid_o           = pmu_all_wired_c;
  assign baseline_frozen_o     = baseline_frozen_c;
  assign l2_eff_used_o         = l2_eff_used_c;
  assign conf_cnt_o            = conf_cnt_q;
  assign dwell_cnt_o           = dwell_cnt_q;
  assign cooldown_cnt_o        = cooldown_cnt_q;
  assign switch_capped_o       = switch_capped_c;
  assign mode_illegal_o        = manual_en_i && !manual_legal_c;
  assign o_window_ctr_o        = window_ctr_q;
  assign o_switch_ctr_o        = switch_ctr_q;
  assign o_abort_ctr_o         = abort_ctr_q;
  assign o_timeout_abort_ctr_o = timeout_abort_ctr_q;

  always_ff @(posedge clk_i) begin : ff_bottleneck_ctrl
    if (rst_i) begin
      active_mode_q       <= PHASE_THROUGHPUT;
      pending_mode_q      <= PHASE_THROUGHPUT;
      classified_phase_q  <= PHASE_THROUGHPUT;
      fsm_q               <= FSM_IDLE;
      ctrl_gen_q          <= 8'd1;
      abort_pulse_q       <= 1'b0;
      last_aborted_q      <= 1'b0;

      win_cyc_q           <= 16'd0;
      acc_fe_q            <= 20'd0;
      acc_br_q            <= 20'd0;
      acc_dep_q           <= 20'd0;
      acc_l1_q            <= 20'd0;
      acc_l2_q            <= 20'd0;
      acc_mshr_q          <= 20'd0;
      acc_comp_q          <= 20'd0;
      acc_vec_q           <= 20'd0;

      cand_phase_q        <= PHASE_THROUGHPUT;
      conf_cnt_q          <= 8'd0;
      dwell_cnt_q         <= 16'd0;
      cooldown_cnt_q      <= 16'd0;
      drain_timer_q       <= 16'd0;
      epoch_cyc_q         <= 16'd0;
      switch_in_epoch_q   <= 16'd0;

      window_ctr_q        <= 32'd0;
      switch_ctr_q        <= 32'd0;
      abort_ctr_q         <= 32'd0;
      timeout_abort_ctr_q <= 32'd0;
    end else begin
      abort_pulse_q <= 1'b0;

      // Switch epoch rollover / reset
      if (switch_cap_reset_i || (epoch_cyc_q + 16'd1 >= 16'(SWITCH_EPOCH_CYC))) begin
        epoch_cyc_q       <= 16'd0;
        switch_in_epoch_q <= 16'd0;
      end else begin
        epoch_cyc_q <= epoch_cyc_q + 16'd1;
      end

      // Trace-accounted PMU window sampling
      if (adaptive_en_i && !manual_en_i) begin
        if (win_tick_c) begin
          win_cyc_q          <= 16'd0;
          acc_fe_q           <= 20'd0;
          acc_br_q           <= 20'd0;
          acc_dep_q          <= 20'd0;
          acc_l1_q           <= 20'd0;
          acc_l2_q           <= 20'd0;
          acc_mshr_q         <= 20'd0;
          acc_comp_q         <= 20'd0;
          acc_vec_q          <= 20'd0;
          window_ctr_q       <= window_ctr_q + 32'd1;
          classified_phase_q <= win_classified_c;

          if (!pmu_all_wired_c) begin
            cand_phase_q <= PHASE_THROUGHPUT;
            conf_cnt_q   <= 8'd0;
          end else if (win_classified_c == active_mode_q) begin
            cand_phase_q <= active_mode_q;
            conf_cnt_q   <= 8'd0;
          end else if (win_classified_c == cand_phase_q) begin
            if (conf_cnt_q != 8'hFF) begin
              conf_cnt_q <= conf_cnt_q + 8'd1;
            end
          end else begin
            cand_phase_q <= win_classified_c;
            conf_cnt_q   <= 8'd1;
          end
        end else begin
          win_cyc_q  <= win_cyc_q + 16'd1;
          acc_fe_q   <= next_acc_fe_c;
          acc_br_q   <= next_acc_br_c;
          acc_dep_q  <= next_acc_dep_c;
          acc_l1_q   <= next_acc_l1_c;
          acc_l2_q   <= next_acc_l2_c;
          acc_mshr_q <= next_acc_mshr_c;
          acc_comp_q <= next_acc_comp_c;
          acc_vec_q  <= next_acc_vec_c;
        end
      end else begin
        win_cyc_q  <= 16'd0;
        acc_fe_q   <= 20'd0;
        acc_br_q   <= 20'd0;
        acc_dep_q  <= 20'd0;
        acc_l1_q   <= 20'd0;
        acc_l2_q   <= 20'd0;
        acc_mshr_q <= 20'd0;
        acc_comp_q <= 20'd0;
        acc_vec_q  <= 20'd0;
        conf_cnt_q <= 8'd0;
      end

      // Safe transition FSM
      unique case (fsm_q)
        FSM_IDLE: begin
          if (dwell_cnt_q != 16'hFFFF) begin
            dwell_cnt_q <= dwell_cnt_q + 16'd1;
          end
          if (want_switch_c) begin
            pending_mode_q <= target_mode_c;
            drain_timer_q  <= 16'd0;
            last_aborted_q <= 1'b0;
            fsm_q          <= FSM_STOP_ADMIT;
          end
        end

        FSM_STOP_ADMIT: begin
          if (irq_abort_i) begin
            pending_mode_q <= active_mode_q;
            abort_pulse_q  <= 1'b1;
            last_aborted_q <= 1'b1;
            abort_ctr_q    <= abort_ctr_q + 32'd1;
`ifdef MOSAIC_BCTRL_MUTANT_NO_COOLDOWN
            cooldown_cnt_q <= 16'd0;
            fsm_q          <= FSM_IDLE;
`else
            if (COOLDOWN == 0) begin
              fsm_q <= FSM_IDLE;
            end else begin
              cooldown_cnt_q <= 16'(COOLDOWN);
              fsm_q          <= FSM_COOLDOWN;
            end
`endif
          end else begin
            fsm_q <= FSM_DRAIN;
          end
        end

        FSM_DRAIN: begin
          if (irq_abort_i || (drain_timer_q >= 16'(DRAIN_TIMEOUT))) begin
            pending_mode_q <= active_mode_q;
            abort_pulse_q  <= 1'b1;
            last_aborted_q <= 1'b1;
            abort_ctr_q    <= abort_ctr_q + 32'd1;
            if (!irq_abort_i) begin
              timeout_abort_ctr_q <= timeout_abort_ctr_q + 32'd1;
            end
`ifdef MOSAIC_BCTRL_MUTANT_NO_COOLDOWN
            cooldown_cnt_q <= 16'd0;
            fsm_q          <= FSM_IDLE;
`else
            if (COOLDOWN == 0) begin
              fsm_q <= FSM_IDLE;
            end else begin
              cooldown_cnt_q <= 16'(COOLDOWN);
              fsm_q          <= FSM_COOLDOWN;
            end
`endif
          end else if (all_drained_c) begin
            fsm_q <= FSM_ACK;
          end else begin
            drain_timer_q <= drain_timer_q + 16'd1;
          end
        end

        FSM_ACK: begin
          if (irq_abort_i || (drain_timer_q >= 16'(DRAIN_TIMEOUT))) begin
            pending_mode_q <= active_mode_q;
            abort_pulse_q  <= 1'b1;
            last_aborted_q <= 1'b1;
            abort_ctr_q    <= abort_ctr_q + 32'd1;
            if (!irq_abort_i) begin
              timeout_abort_ctr_q <= timeout_abort_ctr_q + 32'd1;
            end
`ifdef MOSAIC_BCTRL_MUTANT_NO_COOLDOWN
            cooldown_cnt_q <= 16'd0;
            fsm_q          <= FSM_IDLE;
`else
            if (COOLDOWN == 0) begin
              fsm_q <= FSM_IDLE;
            end else begin
              cooldown_cnt_q <= 16'(COOLDOWN);
              fsm_q          <= FSM_COOLDOWN;
            end
`endif
          end else if (!all_drained_c) begin
            // Late obligation re-opened before ACK: return to DRAIN
            drain_timer_q <= drain_timer_q + 16'd1;
            fsm_q         <= FSM_DRAIN;
          end else if (ack_valid_i) begin
            active_mode_q <= pending_mode_q;
            ctrl_gen_q    <= ctrl_gen_q + 8'd1;
            switch_ctr_q  <= switch_ctr_q + 32'd1;
            if (!switch_cap_reset_i && (epoch_cyc_q + 16'd1 < 16'(SWITCH_EPOCH_CYC))) begin
              switch_in_epoch_q <= switch_in_epoch_q + 16'd1;
            end
            dwell_cnt_q   <= 16'd0;
            conf_cnt_q    <= 8'd0;
            fsm_q         <= FSM_PUBLISH;
          end else begin
            drain_timer_q <= drain_timer_q + 16'd1;
          end
        end

        FSM_PUBLISH: begin
`ifdef MOSAIC_BCTRL_MUTANT_NO_COOLDOWN
          cooldown_cnt_q <= 16'd0;
          fsm_q          <= FSM_IDLE;
`else
          if (COOLDOWN == 0) begin
            cooldown_cnt_q <= 16'd0;
            fsm_q          <= FSM_IDLE;
          end else begin
            cooldown_cnt_q <= 16'(COOLDOWN);
            fsm_q          <= FSM_COOLDOWN;
          end
`endif
        end

        FSM_COOLDOWN: begin
          if (cooldown_cnt_q <= 16'd1) begin
            cooldown_cnt_q <= 16'd0;
            fsm_q          <= FSM_IDLE;
          end else begin
            cooldown_cnt_q <= cooldown_cnt_q - 16'd1;
          end
        end

        default: begin
          fsm_q <= FSM_IDLE;
        end
      endcase
    end
  end

endmodule : mosaic_bottleneck_ctrl

`resetall
`default_nettype wire
