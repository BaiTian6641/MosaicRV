// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-069: Cohort membership FSM for divergence, split, independent trap/IRQ/WFI,
// and opportunistic barrier-free reconvergence.

module mosaic_cohort_fsm #(
    parameter int unsigned NUM_HARTS    = 4,
    parameter int unsigned INIT_CREDITS = 8
) (
    input  logic                        clk,
    input  logic                        rst_n,

    input  logic                        cohort_enable_i,
    input  logic [NUM_HARTS-1:0]        hart_ready_i,
    input  logic [NUM_HARTS*64-1:0]     hart_pc_vec_i,
    input  logic [NUM_HARTS*32-1:0]     hart_insn_vec_i,
    input  logic [NUM_HARTS*2-1:0]      hart_priv_vec_i,
    input  logic [NUM_HARTS*16-1:0]     hart_asid_vec_i,
    input  logic [NUM_HARTS*3-1:0]      hart_frm_vec_i,
    input  logic [NUM_HARTS-1:0]        hart_branch_taken_i,
    input  logic [NUM_HARTS*64-1:0]     hart_branch_target_vec_i,
    input  logic [NUM_HARTS-1:0]        hart_trap_i,
    input  logic [NUM_HARTS*64-1:0]     hart_tvec_vec_i,
    input  logic [NUM_HARTS-1:0]        hart_irq_i,
    input  logic [NUM_HARTS-1:0]        hart_wfi_i,
    input  logic [NUM_HARTS-1:0]        hart_mem_stall_i,

    output logic                        cohort_active_o,
    output logic [NUM_HARTS-1:0]        cohort_mask_o,
    output logic [NUM_HARTS-1:0]        indep_step_mask_o,
    output logic [NUM_HARTS-1:0]        trap_taken_mask_o,
    output logic [NUM_HARTS*64-1:0]     next_pc_vec_o,
    output logic [7:0]                  credits_o,
    output logic [15:0]                 split_count_o,
    output logic [15:0]                 rejoin_count_o
);

    logic                        cohort_active_q;
    logic [NUM_HARTS-1:0]        cohort_mask_q;
    logic [7:0]                  credits_q;
    logic [15:0]                 split_cnt_q;
    logic [15:0]                 rejoin_cnt_q;

    // Reference anchor is lowest ready non-faulting hart
    logic [1:0]  anchor_idx;
    logic        anchor_valid;

    always_comb begin
        anchor_idx   = 2'd0;
        anchor_valid = 1'b0;
        for (int h = 0; h < NUM_HARTS; h++) begin
            if (!anchor_valid && hart_ready_i[h] && !hart_trap_i[h] && !hart_irq_i[h] &&
                !hart_wfi_i[h] && !hart_mem_stall_i[h]) begin
                anchor_idx   = h[1:0];
                anchor_valid = 1'b1;
            end
        end
    end

    logic [NUM_HARTS-1:0] compat_mask;
    logic [NUM_HARTS-1:0] diverge_event_mask;

    always_comb begin
        compat_mask        = '0;
        diverge_event_mask = '0;
        for (int h = 0; h < NUM_HARTS; h++) begin
            logic pc_match, insn_match, ctx_match, br_match;
            pc_match   = (hart_pc_vec_i[h*64 +: 64]   == hart_pc_vec_i[anchor_idx*64 +: 64]);
            insn_match = (hart_insn_vec_i[h*32 +: 32] == hart_insn_vec_i[anchor_idx*32 +: 32]);
            ctx_match  = (hart_priv_vec_i[h*2 +: 2]   == hart_priv_vec_i[anchor_idx*2 +: 2]) &&
                         (hart_asid_vec_i[h*16 +: 16] == hart_asid_vec_i[anchor_idx*16 +: 16]) &&
                         (hart_frm_vec_i[h*3 +: 3]    == hart_frm_vec_i[anchor_idx*3 +: 3]);
            br_match   = (hart_branch_taken_i[h]      == hart_branch_taken_i[anchor_idx]) &&
                         (!hart_branch_taken_i[h] ||
                          (hart_branch_target_vec_i[h*64 +: 64] == hart_branch_target_vec_i[anchor_idx*64 +: 64]));

`ifdef MOSAIC_COHORT_FSM_MUTANT_REJOIN_PC_ONLY
            if (anchor_valid && hart_ready_i[h] && pc_match) begin
                compat_mask[h] = 1'b1;
            end
`else
            if (anchor_valid && hart_ready_i[h] && !hart_trap_i[h] && !hart_irq_i[h] &&
                !hart_wfi_i[h] && !hart_mem_stall_i[h] &&
                pc_match && insn_match && ctx_match && br_match) begin
                compat_mask[h] = 1'b1;
            end
`endif
            if (cohort_mask_q[h] && (!compat_mask[h] || hart_trap_i[h] || hart_irq_i[h] ||
                                     hart_wfi_i[h] || hart_mem_stall_i[h])) begin
                diverge_event_mask[h] = 1'b1;
            end
        end
    end

    // Popcount helper
    function automatic logic [2:0] popcnt4(input logic [NUM_HARTS-1:0] m);
        logic [2:0] c;
        c = 3'd0;
        for (int i = 0; i < NUM_HARTS; i++) begin
            if (m[i]) c = c + 3'd1;
        end
        return c;
    endfunction

    wire [2:0] compat_cnt = popcnt4(compat_mask);
    wire       can_form   = cohort_enable_i && (compat_cnt >= 3'd2);

`ifdef MOSAIC_COHORT_FSM_MUTANT_HOLD_ON_FAULT
    // Mutant: any trap/stall in any hart stalls all harts in the cohort
    wire any_fault_or_stall = |(hart_trap_i | hart_irq_i | hart_wfi_i | hart_mem_stall_i);
    assign cohort_active_o   = can_form && !any_fault_or_stall;
    assign cohort_mask_o     = any_fault_or_stall ? '0 : (can_form ? compat_mask : '0);
    assign indep_step_mask_o = any_fault_or_stall ? '0 : (hart_ready_i & ~cohort_mask_o);
`else
    assign cohort_active_o   = can_form;
    assign cohort_mask_o     = can_form ? compat_mask : '0;
    assign indep_step_mask_o = (hart_ready_i & ~cohort_mask_o & ~hart_wfi_i & ~hart_mem_stall_i);
`endif

`ifdef MOSAIC_COHORT_FSM_MUTANT_DUPLICATE_TRAP
    // Mutant: copies a trap on any member to all ready harts
    assign trap_taken_mask_o = (|(hart_trap_i | hart_irq_i)) ? hart_ready_i : '0;
`else
    assign trap_taken_mask_o = hart_ready_i & (hart_trap_i | hart_irq_i);
`endif

    always_comb begin
        for (int h = 0; h < NUM_HARTS; h++) begin
            if (trap_taken_mask_o[h]) begin
                next_pc_vec_o[h*64 +: 64] = hart_tvec_vec_i[h*64 +: 64];
            end else if (hart_wfi_i[h] || hart_mem_stall_i[h] || !hart_ready_i[h]) begin
                next_pc_vec_o[h*64 +: 64] = hart_pc_vec_i[h*64 +: 64];
            end else if (hart_branch_taken_i[h]) begin
                next_pc_vec_o[h*64 +: 64] = hart_branch_target_vec_i[h*64 +: 64];
            end else begin
                next_pc_vec_o[h*64 +: 64] = hart_pc_vec_i[h*64 +: 64] + 64'd4;
            end
        end
    end

    assign credits_o      = credits_q;
    assign split_count_o  = split_cnt_q;
    assign rejoin_count_o = rejoin_cnt_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cohort_active_q <= 1'b0;
            cohort_mask_q   <= '0;
            credits_q       <= 8'(INIT_CREDITS);
            split_cnt_q     <= 16'd0;
            rejoin_cnt_q    <= 16'd0;
        end else begin
            cohort_active_q <= cohort_active_o;
            cohort_mask_q   <= cohort_mask_o;
            // Credits are conserved across split/rejoin transitions
            credits_q       <= 8'(INIT_CREDITS);

            if (cohort_active_q && (|diverge_event_mask)) begin
                split_cnt_q <= split_cnt_q + 16'd1;
            end
            if (cohort_active_o && (!cohort_active_q || ((cohort_mask_o & ~cohort_mask_q) != '0))) begin
                rejoin_cnt_q <= rejoin_cnt_q + 16'd1;
            end
        end
    end

endmodule
