// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-066: Cross-hart execution resource borrowing broker.
// Allows Hart 0 to borrow idle ALU/MUL execution units from Hart 1 without moving RAT/ROB
// ownership. Preserves home hart identity, MacroTag, return credits, per-hart flush/cancel
// isolation, and STOP_ADMIT -> DRAIN -> ACK -> PUBLISH owner transitions.

module mosaic_hart_borrow #(
    parameter int unsigned MAX_CREDITS = 8,
    parameter int unsigned ROB_IDX_W   = 6,
    parameter int unsigned PRD_W       = 7
) (
    input  logic        clk,
    input  logic        rst_n,

    // Mode configuration: 0=STATIC_PARTITION, 1=EXCLUSIVE_H0, 2=BORROW_H0_FROM_H1
    input  logic [1:0]  target_mode_i,
    output logic [1:0]  active_mode_o,
    output logic [2:0]  fsm_state_o,
    output logic [3:0]  owner_gen_o,

    // Hart 1 donor idle indicator
    input  logic        donor_h1_idle_i,

    // Per-hart flush/cancel
    input  logic [1:0]  flush_valid_i,

    // Issue request from Hart 0 and Hart 1
    input  logic                 h0_req_valid_i,
    output logic                 h0_req_ready_o,
    input  logic                 h0_prefer_borrowed_i,
    input  logic [2:0]           h0_op_i,        // 0=ADD, 1=SUB, 2=XOR, 3=MUL, 4=SLT
    input  logic [63:0]          h0_rs1_i,
    input  logic [63:0]          h0_rs2_i,
    input  logic [ROB_IDX_W-1:0] h0_rob_idx_i,
    input  logic [PRD_W-1:0]     h0_prd_i,
    input  logic [7:0]           h0_macro_tag_i,

    input  logic                 h1_req_valid_i,
    output logic                 h1_req_ready_o,
    input  logic [2:0]           h1_op_i,
    input  logic [63:0]          h1_rs1_i,
    input  logic [63:0]          h1_rs2_i,
    input  logic [ROB_IDX_W-1:0] h1_rob_idx_i,
    input  logic [PRD_W-1:0]     h1_prd_i,
    input  logic [7:0]           h1_macro_tag_i,

    // Home completion writeback channels (strictly per-home-hart RAT/ROB/PRF)
    output logic                 h0_wb_valid_o,
    output logic                 h0_wb_from_borrowed_o,
    output logic [ROB_IDX_W-1:0] h0_wb_rob_idx_o,
    output logic [PRD_W-1:0]     h0_wb_prd_o,
    output logic [7:0]           h0_wb_macro_tag_o,
    output logic [3:0]           h0_wb_owner_gen_o,
    output logic [63:0]          h0_wb_data_o,

    output logic                 h1_wb_valid_o,
    output logic [ROB_IDX_W-1:0] h1_wb_rob_idx_o,
    output logic [PRD_W-1:0]     h1_wb_prd_o,
    output logic [7:0]           h1_wb_macro_tag_o,
    output logic [3:0]           h1_wb_owner_gen_o,
    output logic [63:0]          h1_wb_data_o,

    // Credit and telemetry outputs
    output logic [3:0]  h0_credits_o,
    output logic [3:0]  h1_credits_o,
    output logic [15:0] borrow_issue_count_o,
    output logic [15:0] transition_cycles_o
);

    localparam logic [2:0] FSM_STEADY     = 3'd0;
    localparam logic [2:0] FSM_STOP_ADMIT = 3'd1;
    localparam logic [2:0] FSM_DRAIN      = 3'd2;
    localparam logic [2:0] FSM_ACK        = 3'd3;
    localparam logic [2:0] FSM_PUBLISH    = 3'd4;

    localparam logic [1:0] MODE_STATIC    = 2'd0;
    localparam logic [1:0] MODE_EXCLUSIVE = 2'd1;
    localparam logic [1:0] MODE_BORROW    = 2'd2;

    logic [1:0]  active_mode_q, pending_mode_q;
    logic [2:0]  fsm_q;
    logic [3:0]  owner_gen_q;
    logic [3:0]  h0_credits_q, h1_credits_q;
    logic [15:0] borrow_cnt_q, trans_cycles_q;

    // Local FU0 (1-cycle latency) and Donor FU1 (2-cycle remote transport + execute latency)
    logic                 fu0_valid_q;
    logic                 fu0_home_hart_q;
    logic [ROB_IDX_W-1:0] fu0_rob_idx_q;
    logic [PRD_W-1:0]     fu0_prd_q;
    logic [7:0]           fu0_macro_tag_q;
    logic [3:0]           fu0_gen_q;
    logic [63:0]          fu0_res_q;

    logic                 fu1_s0_valid_q, fu1_s1_valid_q;
    logic                 fu1_s0_home_hart_q, fu1_s1_home_hart_q;
    logic                 fu1_s0_borrowed_q, fu1_s1_borrowed_q;
    logic [ROB_IDX_W-1:0] fu1_s0_rob_idx_q, fu1_s1_rob_idx_q;
    logic [PRD_W-1:0]     fu1_s0_prd_q, fu1_s1_prd_q;
    logic [7:0]           fu1_s0_macro_tag_q, fu1_s1_macro_tag_q;
    logic [3:0]           fu1_s0_gen_q, fu1_s1_gen_q;
    logic [63:0]          fu1_s0_res_q, fu1_s1_res_q;

    assign active_mode_o        = active_mode_q;
    assign fsm_state_o          = fsm_q;
    assign owner_gen_o          = owner_gen_q;
    assign h0_credits_o         = h0_credits_q;
    assign h1_credits_o         = h1_credits_q;
    assign borrow_issue_count_o = borrow_cnt_q;
    assign transition_cycles_o  = trans_cycles_q;

    function automatic logic [63:0] exec_alu(
        input logic [2:0]  op,
        input logic [63:0] a,
        input logic [63:0] b
    );
        unique case (op)
            3'd0: exec_alu = a + b;
            3'd1: exec_alu = a - b;
            3'd2: exec_alu = a ^ b;
            3'd3: exec_alu = a * b;
            3'd4: exec_alu = ($signed(a) < $signed(b)) ? 64'd1 : 64'd0;
            default: exec_alu = a + b;
        endcase
    endfunction

    wire in_flight_any = fu0_valid_q || fu1_s0_valid_q || fu1_s1_valid_q;
    wire can_admit     = (fsm_q == FSM_STEADY);

    wire h0_can_borrow = (active_mode_q == MODE_EXCLUSIVE) ||
                         ((active_mode_q == MODE_BORROW) && donor_h1_idle_i && !h1_req_valid_i);

    wire h0_use_fu1    = can_admit && h0_req_valid_i && (h0_credits_q != 4'd0) &&
                         h0_prefer_borrowed_i && h0_can_borrow && !flush_valid_i[0];
    wire h0_use_fu0    = can_admit && h0_req_valid_i && (h0_credits_q != 4'd0) &&
                         !h0_use_fu1 && !flush_valid_i[0];
    wire h1_use_fu1    = can_admit && h1_req_valid_i && (h1_credits_q != 4'd0) &&
                         (active_mode_q != MODE_EXCLUSIVE) && !h0_use_fu1 && !flush_valid_i[1];

    assign h0_req_ready_o = can_admit && (h0_credits_q != 4'd0) && !flush_valid_i[0] &&
                            (!h0_prefer_borrowed_i || h0_can_borrow || 1'b1);
    assign h1_req_ready_o = can_admit && (h1_credits_q != 4'd0) &&
                            (active_mode_q != MODE_EXCLUSIVE) && !h0_use_fu1 && !flush_valid_i[1];

    // Writeback routing: if both fu0 and fu1_s1 complete for Hart 0 in the same cycle,
    // fu1_s1 completes first and fu0 holds for 1 cycle.
    wire fu1_s1_for_h0 = fu1_s1_valid_q && (fu1_s1_home_hart_q == 1'b0) && !flush_valid_i[0];
    wire fu1_s1_for_h1 = fu1_s1_valid_q && (fu1_s1_home_hart_q == 1'b1) && !flush_valid_i[1];
    wire fu0_for_h0    = fu0_valid_q    && (fu0_home_hart_q    == 1'b0) && !flush_valid_i[0] && !fu1_s1_for_h0;
    wire fu0_hold_h0   = fu0_valid_q    && (fu0_home_hart_q    == 1'b0) && !flush_valid_i[0] && fu1_s1_for_h0;

`ifdef MOSAIC_BORROW_MUTANT_HOME_SWAP
    // Mutant: routes borrowed completion on FU1 to Hart 1's commit domain instead of home Hart 0
    assign h0_wb_valid_o         = fu0_for_h0;
    assign h0_wb_from_borrowed_o = 1'b0;
    assign h0_wb_rob_idx_o       = fu0_rob_idx_q;
    assign h0_wb_prd_o           = fu0_prd_q;
    assign h0_wb_macro_tag_o     = fu0_macro_tag_q;
    assign h0_wb_owner_gen_o     = fu0_gen_q;
    assign h0_wb_data_o          = fu0_res_q;

    assign h1_wb_valid_o         = fu1_s1_valid_q && !flush_valid_i[1];
    assign h1_wb_rob_idx_o       = fu1_s1_rob_idx_q;
    assign h1_wb_prd_o           = fu1_s1_prd_q;
    assign h1_wb_macro_tag_o     = fu1_s1_macro_tag_q;
    assign h1_wb_owner_gen_o     = fu1_s1_gen_q;
    assign h1_wb_data_o          = fu1_s1_res_q;
`else
    assign h0_wb_valid_o         = fu1_s1_for_h0 || fu0_for_h0;
    assign h0_wb_from_borrowed_o = fu1_s1_for_h0 ? fu1_s1_borrowed_q : 1'b0;
    assign h0_wb_rob_idx_o       = fu1_s1_for_h0 ? fu1_s1_rob_idx_q   : fu0_rob_idx_q;
    assign h0_wb_prd_o           = fu1_s1_for_h0 ? fu1_s1_prd_q       : fu0_prd_q;
    assign h0_wb_macro_tag_o     = fu1_s1_for_h0 ? fu1_s1_macro_tag_q : fu0_macro_tag_q;
    assign h0_wb_owner_gen_o     = fu1_s1_for_h0 ? fu1_s1_gen_q       : fu0_gen_q;
    assign h0_wb_data_o          = fu1_s1_for_h0 ? fu1_s1_res_q       : fu0_res_q;

    assign h1_wb_valid_o         = fu1_s1_for_h1;
    assign h1_wb_rob_idx_o       = fu1_s1_rob_idx_q;
    assign h1_wb_prd_o           = fu1_s1_prd_q;
    assign h1_wb_macro_tag_o     = fu1_s1_macro_tag_q;
    assign h1_wb_owner_gen_o     = fu1_s1_gen_q;
    assign h1_wb_data_o          = fu1_s1_res_q;
`endif

    // Credit delta calculation
    logic signed [4:0] h0_credit_delta, h1_credit_delta;
    always_comb begin
        h0_credit_delta = 5'sd0;
        h1_credit_delta = 5'sd0;

        if (flush_valid_i[0]) begin
            // Restore credits for all flushed Hart 0 in-flight ops
            if (fu0_valid_q && (fu0_home_hart_q == 1'b0))       h0_credit_delta += 5'sd1;
            if (fu1_s0_valid_q && (fu1_s0_home_hart_q == 1'b0)) h0_credit_delta += 5'sd1;
            if (fu1_s1_valid_q && (fu1_s1_home_hart_q == 1'b0)) h0_credit_delta += 5'sd1;
        end else begin
            if ((h0_use_fu0 && !fu0_hold_h0) || h0_use_fu1) begin
                h0_credit_delta -= 5'sd1;
            end
`ifndef MOSAIC_BORROW_MUTANT_CREDIT_LEAK
            if (h0_wb_valid_o) begin
                h0_credit_delta += 5'sd1;
            end
`else
            if (h0_wb_valid_o && !h0_wb_from_borrowed_o) begin
                h0_credit_delta += 5'sd1;
            end
`endif
        end

        if (flush_valid_i[1]) begin
            if (fu1_s0_valid_q && (fu1_s0_home_hart_q == 1'b1)) h1_credit_delta += 5'sd1;
            if (fu1_s1_valid_q && (fu1_s1_home_hart_q == 1'b1)) h1_credit_delta += 5'sd1;
        end else begin
            if (h1_use_fu1) begin
                h1_credit_delta -= 5'sd1;
            end
            if (h1_wb_valid_o) begin
                h1_credit_delta += 5'sd1;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active_mode_q      <= MODE_STATIC;
            pending_mode_q     <= MODE_STATIC;
            fsm_q              <= FSM_STEADY;
            owner_gen_q        <= 4'd1;
            h0_credits_q       <= 4'(MAX_CREDITS);
            h1_credits_q       <= 4'(MAX_CREDITS);
            borrow_cnt_q       <= 16'd0;
            trans_cycles_q     <= 16'd0;

            fu0_valid_q        <= 1'b0;
            fu0_home_hart_q    <= 1'b0;
            fu0_rob_idx_q      <= {ROB_IDX_W{1'b0}};
            fu0_prd_q          <= {PRD_W{1'b0}};
            fu0_macro_tag_q    <= 8'd0;
            fu0_gen_q          <= 4'd0;
            fu0_res_q          <= 64'd0;

            fu1_s0_valid_q     <= 1'b0;
            fu1_s0_home_hart_q <= 1'b0;
            fu1_s0_borrowed_q  <= 1'b0;
            fu1_s0_rob_idx_q   <= {ROB_IDX_W{1'b0}};
            fu1_s0_prd_q       <= {PRD_W{1'b0}};
            fu1_s0_macro_tag_q <= 8'd0;
            fu1_s0_gen_q       <= 4'd0;
            fu1_s0_res_q       <= 64'd0;

            fu1_s1_valid_q     <= 1'b0;
            fu1_s1_home_hart_q <= 1'b0;
            fu1_s1_borrowed_q  <= 1'b0;
            fu1_s1_rob_idx_q   <= {ROB_IDX_W{1'b0}};
            fu1_s1_prd_q       <= {PRD_W{1'b0}};
            fu1_s1_macro_tag_q <= 8'd0;
            fu1_s1_gen_q       <= 4'd0;
            fu1_s1_res_q       <= 64'd0;
        end else begin
            h0_credits_q <= 4'(signed'({1'b0, h0_credits_q}) + h0_credit_delta);
            h1_credits_q <= 4'(signed'({1'b0, h1_credits_q}) + h1_credit_delta);

            // Owner transition FSM
            unique case (fsm_q)
                FSM_STEADY: begin
                    if (target_mode_i != active_mode_q) begin
                        pending_mode_q <= target_mode_i;
`ifdef MOSAIC_BORROW_MUTANT_NO_DRAIN
                        active_mode_q  <= target_mode_i;
                        owner_gen_q    <= owner_gen_q + 4'd1;
`else
                        fsm_q          <= FSM_STOP_ADMIT;
                        trans_cycles_q <= trans_cycles_q + 16'd1;
`endif
                    end
                end
                FSM_STOP_ADMIT: begin
                    fsm_q          <= FSM_DRAIN;
                    trans_cycles_q <= trans_cycles_q + 16'd1;
                end
                FSM_DRAIN: begin
                    trans_cycles_q <= trans_cycles_q + 16'd1;
                    if (!in_flight_any) begin
                        fsm_q <= FSM_ACK;
                    end
                end
                FSM_ACK: begin
                    trans_cycles_q <= trans_cycles_q + 16'd1;
                    fsm_q          <= FSM_PUBLISH;
                end
                FSM_PUBLISH: begin
                    trans_cycles_q <= trans_cycles_q + 16'd1;
                    active_mode_q  <= pending_mode_q;
                    owner_gen_q    <= owner_gen_q + 4'd1;
                    fsm_q          <= FSM_STEADY;
                end
                default: fsm_q <= FSM_STEADY;
            endcase

            // Local FU0 pipeline
            if (flush_valid_i[0] && (fu0_home_hart_q == 1'b0)) begin
                fu0_valid_q <= 1'b0;
            end else if (!fu0_hold_h0) begin
                if (h0_use_fu0) begin
                    fu0_valid_q     <= 1'b1;
                    fu0_home_hart_q <= 1'b0;
                    fu0_rob_idx_q   <= h0_rob_idx_i;
                    fu0_prd_q       <= h0_prd_i;
                    fu0_macro_tag_q <= h0_macro_tag_i;
                    fu0_gen_q       <= owner_gen_q;
                    fu0_res_q       <= exec_alu(h0_op_i, h0_rs1_i, h0_rs2_i);
                end else begin
                    fu0_valid_q <= 1'b0;
                end
            end

            // Donor FU1 stage 1 (from stage 0)
            if ((flush_valid_i[0] && (fu1_s0_home_hart_q == 1'b0)) ||
                (flush_valid_i[1] && (fu1_s0_home_hart_q == 1'b1))) begin
                fu1_s1_valid_q <= 1'b0;
            end else begin
                fu1_s1_valid_q     <= fu1_s0_valid_q;
                fu1_s1_home_hart_q <= fu1_s0_home_hart_q;
                fu1_s1_borrowed_q  <= fu1_s0_borrowed_q;
                fu1_s1_rob_idx_q   <= fu1_s0_rob_idx_q;
                fu1_s1_prd_q       <= fu1_s0_prd_q;
                fu1_s1_macro_tag_q <= fu1_s0_macro_tag_q;
                fu1_s1_gen_q       <= fu1_s0_gen_q;
                fu1_s1_res_q       <= fu1_s0_res_q;
            end

            // Donor FU1 stage 0 (issue)
            if (h0_use_fu1) begin
                fu1_s0_valid_q     <= 1'b1;
                fu1_s0_home_hart_q <= 1'b0;
                fu1_s0_borrowed_q  <= 1'b1;
                fu1_s0_rob_idx_q   <= h0_rob_idx_i;
                fu1_s0_prd_q       <= h0_prd_i;
                fu1_s0_macro_tag_q <= h0_macro_tag_i;
                fu1_s0_gen_q       <= owner_gen_q;
                fu1_s0_res_q       <= exec_alu(h0_op_i, h0_rs1_i, h0_rs2_i);
                borrow_cnt_q       <= borrow_cnt_q + 16'd1;
            end else if (h1_use_fu1) begin
                fu1_s0_valid_q     <= 1'b1;
                fu1_s0_home_hart_q <= 1'b1;
                fu1_s0_borrowed_q  <= 1'b0;
                fu1_s0_rob_idx_q   <= h1_rob_idx_i;
                fu1_s0_prd_q       <= h1_prd_i;
                fu1_s0_macro_tag_q <= h1_macro_tag_i;
                fu1_s0_gen_q       <= owner_gen_q;
                fu1_s0_res_q       <= exec_alu(h1_op_i, h1_rs1_i, h1_rs2_i);
            end else begin
                fu1_s0_valid_q <= 1'b0;
            end
        end
    end

endmodule
