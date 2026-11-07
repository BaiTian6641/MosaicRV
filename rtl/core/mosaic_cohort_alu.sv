// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-068: Cohort ALU execution with independent per-member completion.
// One decoded operation template drives per-member scalar operands (up to NUM_LANES=4).
// Active members complete exactly once to their own PRF/ROB tags; inactive lanes produce
// zero write/CSR/memory side effects; a fault in one member splits/traps only that member.

module mosaic_cohort_alu #(
    parameter int unsigned NUM_LANES = 4
) (
    input  logic                        clk,
    input  logic                        rst_n,

    input  logic                        issue_valid_i,
    input  logic [3:0]                  template_op_i,  // 0=ADD,1=SUB,2=AND,3=OR,4=XOR,5=SLL,6=SRL,7=SLT
    input  logic [NUM_LANES-1:0]        member_mask_i,
    input  logic [NUM_LANES-1:0]        member_kill_i,
    input  logic [NUM_LANES-1:0]        member_fault_in_i,
    input  logic [NUM_LANES*64-1:0]     rs1_vec_i,
    input  logic [NUM_LANES*64-1:0]     rs2_vec_i,
    input  logic [NUM_LANES*6-1:0]      rob_idx_vec_i,
    input  logic [NUM_LANES*7-1:0]      prd_vec_i,

    output logic [NUM_LANES-1:0]        wb_valid_o,
    output logic [NUM_LANES-1:0]        wb_fault_o,
    output logic [NUM_LANES*64-1:0]     wb_data_vec_o,
    output logic [NUM_LANES*6-1:0]      wb_rob_idx_vec_o,
    output logic [NUM_LANES*7-1:0]      wb_prd_vec_o,
    output logic [15:0]                 active_completions_o
);

    function automatic logic [63:0] eval_op(
        input logic [3:0]  op,
        input logic [63:0] a,
        input logic [63:0] b
    );
        unique case (op)
            4'd0: return a + b;
            4'd1: return a - b;
            4'd2: return a & b;
            4'd3: return a | b;
            4'd4: return a ^ b;
            4'd5: return a << b[5:0];
            4'd6: return a >> b[5:0];
            4'd7: return ($signed(a) < $signed(b)) ? 64'd1 : 64'd0;
            default: return a + b;
        endcase
    endfunction

    logic [NUM_LANES-1:0]    wb_valid_q;
    logic [NUM_LANES-1:0]    wb_fault_q;
    logic [NUM_LANES*64-1:0] wb_data_q;
    logic [NUM_LANES*6-1:0]  wb_rob_q;
    logic [NUM_LANES*7-1:0]  wb_prd_q;
    logic [15:0]             comp_cnt_q;

    assign wb_valid_o           = wb_valid_q;
    assign wb_fault_o           = wb_fault_q;
    assign wb_data_vec_o        = wb_data_q;
    assign wb_rob_idx_vec_o     = wb_rob_q;
    assign wb_prd_vec_o         = wb_prd_q;
    assign active_completions_o = comp_cnt_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wb_valid_q <= '0;
            wb_fault_q <= '0;
            wb_data_q  <= '0;
            wb_rob_q   <= '0;
            wb_prd_q   <= '0;
            comp_cnt_q <= 16'd0;
        end else begin
            logic [15:0] delta;
            delta = 16'd0;
            for (int m = 0; m < NUM_LANES; m++) begin
                logic active;
                logic fault_m;
                logic [63:0] a_m, b_m, res_m;

`ifdef MOSAIC_COHORT_ALU_MUTANT_INACTIVE_WRITE
                active = issue_valid_i && !member_kill_i[m];
`else
                active = issue_valid_i && member_mask_i[m] && !member_kill_i[m];
`endif

`ifdef MOSAIC_COHORT_ALU_MUTANT_BROADCAST_FAULT
                fault_m = |(member_fault_in_i & member_mask_i);
`else
                fault_m = member_fault_in_i[m];
`endif

`ifdef MOSAIC_COHORT_ALU_MUTANT_LANE0_COPY
                a_m = rs1_vec_i[0 +: 64];
                b_m = rs2_vec_i[0 +: 64];
`else
                a_m = rs1_vec_i[m*64 +: 64];
                b_m = rs2_vec_i[m*64 +: 64];
`endif
                res_m = eval_op(template_op_i, a_m, b_m);

                if (active) begin
                    wb_valid_q[m]          <= !fault_m;
                    wb_fault_q[m]          <= fault_m;
                    wb_data_q[m*64 +: 64]  <= fault_m ? 64'd0 : res_m;
                    wb_rob_q[m*6 +: 6]     <= rob_idx_vec_i[m*6 +: 6];
                    wb_prd_q[m*7 +: 7]     <= prd_vec_i[m*7 +: 7];
                    if (!fault_m) begin
                        delta = delta + 16'd1;
                    end
                end else begin
                    wb_valid_q[m]          <= 1'b0;
                    wb_fault_q[m]          <= 1'b0;
                    wb_data_q[m*64 +: 64]  <= 64'd0;
                    wb_rob_q[m*6 +: 6]     <= 6'd0;
                    wb_prd_q[m*7 +: 7]     <= 7'd0;
                end
            end
            comp_cnt_q <= comp_cnt_q + delta;
        end
    end

endmodule
