// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-067: Transparent cohort eligibility detector (shared template, independent commit).
// Verifies that two harts form a cohort ONLY when instruction bits, length, privilege mode,
// ASID/VM configuration, FP rounding mode (frm), vector vtype, fetch fault status, and FENCE.I
// epoch match AND the instruction is an eligible side-effect-free template class. Never blocks
// a ready hart when the other hart is not ready, and preserves independent ROB/RAT identities.

module mosaic_cohort_detect (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        cohort_enable_i,

    // Hart 0 candidate decode slot
    input  logic        h0_valid_i,
    input  logic [63:0] h0_pc_i,
    input  logic [31:0] h0_insn_i,
    input  logic [1:0]  h0_len_i,        // 2=16b compressed, 3=32b
    input  logic [1:0]  h0_priv_i,
    input  logic [15:0] h0_asid_i,
    input  logic [3:0]  h0_vm_mode_i,
    input  logic [2:0]  h0_frm_i,
    input  logic [10:0] h0_vtype_i,
    input  logic [7:0]  h0_fencei_gen_i,
    input  logic        h0_fetch_fault_i,
    input  logic        h0_irq_pending_i,
    input  logic        h0_is_pure_alu_i,
    input  logic [5:0]  h0_rob_idx_i,

    // Hart 1 candidate decode slot
    input  logic        h1_valid_i,
    input  logic [63:0] h1_pc_i,
    input  logic [31:0] h1_insn_i,
    input  logic [1:0]  h1_len_i,
    input  logic [1:0]  h1_priv_i,
    input  logic [15:0] h1_asid_i,
    input  logic [3:0]  h1_vm_mode_i,
    input  logic [2:0]  h1_frm_i,
    input  logic [10:0] h1_vtype_i,
    input  logic [7:0]  h1_fencei_gen_i,
    input  logic        h1_fetch_fault_i,
    input  logic        h1_irq_pending_i,
    input  logic        h1_is_pure_alu_i,
    input  logic [5:0]  h1_rob_idx_i,

    // Outputs
    output logic        cohort_formed_o,
    output logic [1:0]  member_mask_o,
    output logic [7:0]  reject_reason_o, // bitmask of mismatch reasons when both valid
    output logic        h0_dispatch_valid_o,
    output logic        h1_dispatch_valid_o,
    output logic [5:0]  h0_dispatch_rob_idx_o,
    output logic [5:0]  h1_dispatch_rob_idx_o,
    output logic [15:0] template_gen_o,
    output logic [15:0] cohort_count_o,
    output logic [15:0] reject_count_o
);

    // Reject reason bit positions
    localparam int REASON_INSN_MISMATCH   = 0;
    localparam int REASON_LEN_MISMATCH    = 1;
    localparam int REASON_PRIV_MISMATCH   = 2;
    localparam int REASON_ASID_VM_MISMATCH= 3;
    localparam int REASON_FRM_VTYPE_MISM  = 4;
    localparam int REASON_FENCEI_EPOCH    = 5;
    localparam int REASON_FAULT_OR_IRQ    = 6;
    localparam int REASON_NOT_PURE_ALU    = 7;

    logic [7:0] reasons;
    always_comb begin
        reasons = 8'd0;
        if (h0_valid_i && h1_valid_i) begin
`ifdef MOSAIC_COHORT_MUTANT_PC_ONLY
            // Mutant: matches solely on PC equality, ignoring instruction/ASID/privilege/frm
            if (h0_pc_i != h1_pc_i) begin
                reasons[REASON_INSN_MISMATCH] = 1'b1;
            end
`else
            if (h0_insn_i != h1_insn_i) begin
                reasons[REASON_INSN_MISMATCH] = 1'b1;
            end
            if (h0_len_i != h1_len_i) begin
                reasons[REASON_LEN_MISMATCH] = 1'b1;
            end
            if (h0_priv_i != h1_priv_i) begin
                reasons[REASON_PRIV_MISMATCH] = 1'b1;
            end
`ifndef MOSAIC_COHORT_MUTANT_IGNORE_ASID
            if ((h0_asid_i != h1_asid_i) || (h0_vm_mode_i != h1_vm_mode_i)) begin
                reasons[REASON_ASID_VM_MISMATCH] = 1'b1;
            end
`endif
`ifndef MOSAIC_COHORT_MUTANT_IGNORE_FRM
            if ((h0_frm_i != h1_frm_i) || (h0_vtype_i != h1_vtype_i)) begin
                reasons[REASON_FRM_VTYPE_MISM] = 1'b1;
            end
`endif
            if (h0_fencei_gen_i != h1_fencei_gen_i) begin
                reasons[REASON_FENCEI_EPOCH] = 1'b1;
            end
            if (h0_fetch_fault_i || h1_fetch_fault_i || h0_irq_pending_i || h1_irq_pending_i) begin
                reasons[REASON_FAULT_OR_IRQ] = 1'b1;
            end
            if (!h0_is_pure_alu_i || !h1_is_pure_alu_i) begin
                reasons[REASON_NOT_PURE_ALU] = 1'b1;
            end
`endif
        end
    end

    wire eligible_pair = cohort_enable_i && h0_valid_i && h1_valid_i && (reasons == 8'd0);

    assign cohort_formed_o       = eligible_pair;
    assign member_mask_o         = eligible_pair ? 2'b11 : {h1_valid_i, h0_valid_i};
    assign reject_reason_o       = (h0_valid_i && h1_valid_i) ? reasons : 8'd0;

    // Independent forward progress: a non-ready or rejected peer never stalls a ready hart,
    // and each member keeps its own distinct ROB index.
    assign h0_dispatch_valid_o   = h0_valid_i;
    assign h1_dispatch_valid_o   = h1_valid_i;
    assign h0_dispatch_rob_idx_o = h0_rob_idx_i;
    assign h1_dispatch_rob_idx_o = h1_rob_idx_i;

    logic [15:0] template_gen_q, cohort_cnt_q, reject_cnt_q;
    assign template_gen_o = template_gen_q;
    assign cohort_count_o = cohort_cnt_q;
    assign reject_count_o = reject_cnt_q;

    wire _unused_pc = ^(h0_pc_i ^ h1_pc_i);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            template_gen_q <= 16'd1;
            cohort_cnt_q   <= 16'd0;
            reject_cnt_q   <= 16'd0;
        end else begin
            if (eligible_pair) begin
                template_gen_q <= template_gen_q + 16'd1;
                cohort_cnt_q   <= cohort_cnt_q + 16'd1;
            end else if (h0_valid_i && h1_valid_i && cohort_enable_i) begin
                reject_cnt_q   <= reject_cnt_q + 16'd1;
            end
        end
    end

endmodule
