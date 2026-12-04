// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-071: Hybrid personality controller with slow-timescale PMU sampling,
// minimum residence window, hysteresis, and STOP_ADMIT -> DRAIN -> ACK -> PUBLISH
// generation transitions without processor re-initialization or zero-progress thrashing.

module mosaic_personality_ctrl #(
    parameter int unsigned MIN_RESIDENCE = 16,
    parameter int unsigned HYST_DELTA    = 12,
    parameter int unsigned LANES_MAX     = 8
) (
    input  logic        clk,
    input  logic        rst_n,

    // Control inputs
    input  logic        adaptive_enable_i,
    input  logic [2:0]  explicit_mode_i,   // 0=SCALAR, 1=SMT, 2=BORROW, 3=RVV, 4=COHORT
    input  logic        in_flight_busy_i,

    // PMU telemetry inputs (0..100 scale)
    input  logic [7:0]  pmu_scalar_crit_i,
    input  logic [7:0]  pmu_smt_util_i,
    input  logic [7:0]  pmu_vec_density_i,
    input  logic [7:0]  pmu_cohort_match_i,

    // Outputs
    output logic [2:0]  active_mode_o,
    output logic [2:0]  fsm_state_o,
    output logic [7:0]  owner_gen_o,
    output logic        admit_enable_o,
    output logic [4:0]  lane_quota_h0_o,
    output logic [4:0]  lane_quota_h1_o,
    output logic [15:0] switch_count_o,
    output logic [15:0] useful_cycles_o,
    output logic [15:0] drain_cycles_o
);

    localparam logic [2:0] PERS_SCALAR = 3'd0;
    localparam logic [2:0] PERS_SMT    = 3'd1;
    localparam logic [2:0] PERS_BORROW = 3'd2;
    localparam logic [2:0] PERS_RVV    = 3'd3;
    localparam logic [2:0] PERS_COHORT = 3'd4;

    localparam logic [2:0] ST_STEADY     = 3'd0;
    localparam logic [2:0] ST_STOP_ADMIT = 3'd1;
    localparam logic [2:0] ST_DRAIN      = 3'd2;
    localparam logic [2:0] ST_ACK        = 3'd3;
    localparam logic [2:0] ST_PUBLISH    = 3'd4;

    logic [2:0]  active_mode_q, pending_mode_q;
    logic [2:0]  fsm_q;
    logic [7:0]  gen_q;
    logic [15:0] residence_q;
    logic [15:0] switch_cnt_q, useful_cnt_q, drain_cnt_q;

    // Score each personality based on PMU metrics
    function automatic logic [7:0] mode_score(
        input logic [2:0] m,
        input logic [7:0] sc,
        input logic [7:0] smt,
        input logic [7:0] vec,
        input logic [7:0] coh
    );
        unique case (m)
            PERS_SCALAR: mode_score = sc;
            PERS_SMT:    mode_score = smt;
            PERS_BORROW: mode_score = (sc > smt) ? ((sc >> 1) + 8'd25) : 8'd10;
            PERS_RVV:    mode_score = vec;
            PERS_COHORT: mode_score = coh;
            default:     mode_score = sc;
        endcase
    endfunction

    logic [2:0] best_adaptive_mode;
    logic [7:0] best_score, cur_score;

    always_comb begin : comb_pers_score
        logic [7:0] s;
        best_adaptive_mode = active_mode_q;
        cur_score          = mode_score(active_mode_q, pmu_scalar_crit_i, pmu_smt_util_i,
                                        pmu_vec_density_i, pmu_cohort_match_i);
        best_score         = cur_score;
        s                  = 8'd0;

        for (int m = 0; m < 5; m++) begin
            s = mode_score(m[2:0], pmu_scalar_crit_i, pmu_smt_util_i,
                           pmu_vec_density_i, pmu_cohort_match_i);
            if (s > best_score) begin
                best_score         = s;
                best_adaptive_mode = m[2:0];
            end
        end
    end

    wire [2:0] desired_mode = adaptive_enable_i ? best_adaptive_mode : explicit_mode_i;

`ifdef MOSAIC_PERS_MUTANT_NO_HYSTERESIS
    wire residence_ok = 1'b1;
    wire hyst_ok      = 1'b1;
`else
    wire residence_ok = (residence_q >= 16'(MIN_RESIDENCE));
    wire hyst_ok      = !adaptive_enable_i ||
                        ({1'b0, best_score} >= ({1'b0, cur_score} + 9'(HYST_DELTA)));
`endif

    wire trigger_switch = (fsm_q == ST_STEADY) && (desired_mode != active_mode_q) &&
                          residence_ok && hyst_ok;

    assign active_mode_o  = active_mode_q;
    assign fsm_state_o    = fsm_q;
    assign owner_gen_o    = gen_q;
    assign admit_enable_o = (fsm_q == ST_STEADY);
    assign switch_count_o = switch_cnt_q;
    assign useful_cycles_o= useful_cnt_q;
    assign drain_cycles_o = drain_cnt_q;

    // Wave 20B.2: Prevent LANES_HALF / LANES_3Q underflow to 0 when LANES_MAX == 1
    // (e.g., W4_SMT with 1 VPU lane) while preserving exact LANES_MAX >= 2 quotas.
    localparam int unsigned LANES_HALF_U = (LANES_MAX > 1) ? (LANES_MAX >> 1) : LANES_MAX;
    localparam int unsigned LANES_3Q_U   = (LANES_MAX > 1) ? ((LANES_MAX * 3) >> 2) : LANES_MAX;
    localparam logic [4:0]  LANES_ALL    = 5'(LANES_MAX);
    localparam logic [4:0]  LANES_HALF   = 5'(LANES_HALF_U);
    localparam logic [4:0]  LANES_REM    = 5'(LANES_MAX - LANES_HALF_U);
    localparam logic [4:0]  LANES_3Q     = 5'(LANES_3Q_U);
    localparam logic [4:0]  LANES_1Q     = 5'(LANES_MAX - LANES_3Q_U);

    always_comb begin : comb_lane_quota
        unique case (active_mode_q)
            PERS_SCALAR: begin lane_quota_h0_o = LANES_ALL;  lane_quota_h1_o = 5'd0;      end
            PERS_SMT:    begin lane_quota_h0_o = LANES_HALF; lane_quota_h1_o = LANES_REM; end
            PERS_BORROW: begin lane_quota_h0_o = LANES_3Q;   lane_quota_h1_o = LANES_1Q;  end
            PERS_RVV:    begin lane_quota_h0_o = LANES_ALL;  lane_quota_h1_o = 5'd0;      end
            PERS_COHORT: begin lane_quota_h0_o = LANES_HALF; lane_quota_h1_o = LANES_REM; end
            default:     begin lane_quota_h0_o = LANES_HALF; lane_quota_h1_o = LANES_REM; end
        endcase
    end

    // Wave 20B.2 RDC hygiene: synchronous active-low reset removes async
    // `negedge rst_n` SYNCASYNCNET hazard when driven from core sync reset.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            active_mode_q  <= PERS_SCALAR;
            pending_mode_q <= PERS_SCALAR;
            fsm_q          <= ST_STEADY;
            gen_q          <= 8'd1;
            residence_q    <= 16'd0;
            switch_cnt_q   <= 16'd0;
            useful_cnt_q   <= 16'd0;
            drain_cnt_q    <= 16'd0;
        end else begin
            unique case (fsm_q)
                ST_STEADY: begin
                    residence_q  <= residence_q + 16'd1;
                    useful_cnt_q <= useful_cnt_q + 16'd1;
                    if (trigger_switch) begin
                        pending_mode_q <= desired_mode;
`ifdef MOSAIC_PERS_MUTANT_SKIP_DRAIN
                        active_mode_q  <= desired_mode;
                        gen_q          <= gen_q + 8'd1;
                        residence_q    <= 16'd0;
                        switch_cnt_q   <= switch_cnt_q + 16'd1;
`else
                        fsm_q          <= ST_STOP_ADMIT;
`endif
                    end
                end
                ST_STOP_ADMIT: begin
                    drain_cnt_q <= drain_cnt_q + 16'd1;
                    fsm_q       <= ST_DRAIN;
                end
                ST_DRAIN: begin
                    drain_cnt_q <= drain_cnt_q + 16'd1;
                    if (!in_flight_busy_i) begin
                        fsm_q <= ST_ACK;
                    end
                end
                ST_ACK: begin
                    drain_cnt_q <= drain_cnt_q + 16'd1;
                    fsm_q       <= ST_PUBLISH;
                end
                ST_PUBLISH: begin
                    drain_cnt_q  <= drain_cnt_q + 16'd1;
                    active_mode_q<= pending_mode_q;
                    gen_q        <= gen_q + 8'd1;
                    residence_q  <= 16'd0;
                    switch_cnt_q <= switch_cnt_q + 16'd1;
                    fsm_q        <= ST_STEADY;
                end
                default: fsm_q <= ST_STEADY;
            endcase
        end
    end

endmodule
