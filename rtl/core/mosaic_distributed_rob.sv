// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-074: Segmented/distributed ROB retirement protocol controller.
// Maintains a per-hart global commit sequence frontier across distributed ROB segments,
// enforces retire-token ownership, prevents local segment completion from retiring ahead
// of older incomplete or faulting instructions regardless of network delay, and coordinates
// cross-segment flush/recovery on exception or wrap/token errors.

module mosaic_distributed_rob #(
    parameter int unsigned NUM_SEGMENTS = 4,
    parameter int unsigned SEG_ENTRIES  = 4,
    parameter int unsigned TOTAL_CAP    = NUM_SEGMENTS * SEG_ENTRIES,
    parameter int unsigned IDX_W        = (TOTAL_CAP <= 1) ? 1 : $clog2(TOTAL_CAP),
    parameter int unsigned CNT_W        = $clog2(TOTAL_CAP + 1),
    parameter int unsigned SEQ_W        = ((IDX_W + 2) > 8) ? (IDX_W + 2) : 8
) (
    input  logic        clk,
    input  logic        rst_n,

    // Allocation interface
    input  logic                 alloc_valid_i,
    output logic                 alloc_ready_o,
    input  logic [1:0]           alloc_seg_i,
    input  logic [63:0]          alloc_pc_i,
    input  logic [4:0]           alloc_rd_i,
    output logic [SEQ_W-1:0]     alloc_seq_o,

    // Out-of-order completion / exception notification from any segment
    input  logic                 comp_valid_i,
    input  logic [SEQ_W-1:0]     comp_seq_i,
    input  logic [63:0]          comp_value_i,
    input  logic                 comp_fault_i,
    input  logic [5:0]           comp_cause_i,

    // Token / integrity fault injection inputs (for negative protocol verification)
    input  logic                 inject_lost_token_i,
    input  logic                 recover_token_i,

    // Architectural retirement / trap output (strictly oldest-first global sequence)
    output logic                 retire_valid_o,
    output logic                 retire_trap_o,
    output logic [SEQ_W-1:0]     retire_seq_o,
    output logic [1:0]           retire_seg_o,
    output logic [63:0]          retire_pc_o,
    output logic [4:0]           retire_rd_o,
    output logic [63:0]          retire_value_o,
    output logic [5:0]           retire_cause_o,

    // Cross-segment recovery / status outputs
    output logic [NUM_SEGMENTS-1:0] seg_flush_mask_o,
    output logic [SEQ_W-1:0]        head_seq_o,
    output logic [SEQ_W-1:0]        tail_seq_o,
    output logic [1:0]              token_owner_seg_o,
    output logic                    token_fault_stall_o,
    output logic [CNT_W-1:0]        live_count_o
);

    // Compact valid/done/fault control vectors (reset); bulk payload arrays
    // live in a dedicated unreset always_ff for Slang [RegisterHasNoReset] / SRAM.
    logic [TOTAL_CAP-1:0] entry_valid_q;
    logic [TOTAL_CAP-1:0] entry_done_q;
    logic [TOTAL_CAP-1:0] entry_fault_q;
    logic [SEQ_W-1:0]     entry_seq_q   [0:TOTAL_CAP-1];
    logic [1:0]           entry_seg_q   [0:TOTAL_CAP-1];
    logic [63:0]          entry_pc_q    [0:TOTAL_CAP-1];
    logic [4:0]           entry_rd_q    [0:TOTAL_CAP-1];
    logic [63:0]          entry_val_q   [0:TOTAL_CAP-1];
    logic [5:0]           entry_cause_q [0:TOTAL_CAP-1];

    logic [SEQ_W-1:0] head_seq_q, tail_seq_q;
    logic [CNT_W-1:0] count_q;
    logic             token_lost_q;

`ifdef MOSAIC_DROB_MUTANT_IDX_TRUNC
    // NEGATIVE CONTROL: pre-Wave-10E hardcoded 4-bit slot index wrap on wide DROB
    wire [IDX_W-1:0] head_idx = IDX_W'(head_seq_q[3:0]);
    wire [IDX_W-1:0] tail_idx = IDX_W'(tail_seq_q[3:0]);
`else
    wire [IDX_W-1:0] head_idx = head_seq_q[IDX_W-1:0];
    wire [IDX_W-1:0] tail_idx = tail_seq_q[IDX_W-1:0];
`endif

    assign alloc_ready_o       = (count_q < CNT_W'(TOTAL_CAP)) && !token_lost_q;
    assign alloc_seq_o         = tail_seq_q;
    assign head_seq_o          = head_seq_q;
    assign tail_seq_o          = tail_seq_q;
    assign token_owner_seg_o   = entry_valid_q[head_idx] ? entry_seg_q[head_idx] : 2'd0;
    assign token_fault_stall_o = token_lost_q;
    assign live_count_o        = count_q;

    // Select retirement slot
    logic             can_retire;
    logic [IDX_W-1:0] retire_idx;

    always_comb begin
        can_retire = 1'b0;
        retire_idx = head_idx;

`ifdef MOSAIC_DROB_MUTANT_LOCAL_EARLY_RETIRE
        // Mutant: retires any completed segment entry even if older head_idx is not done
        for (int unsigned i = 0; i < TOTAL_CAP; i++) begin
            if (!can_retire && entry_valid_q[i] && entry_done_q[i]) begin
                can_retire = 1'b1;
                retire_idx = i[IDX_W-1:0];
            end
        end
`elsif MOSAIC_DROB_MUTANT_YOUNGER_BYPASS_FAULT
        // Mutant: skips over a faulting head entry to retire a completed younger entry
        if (entry_valid_q[head_idx] && entry_done_q[head_idx] && !entry_fault_q[head_idx]) begin
            can_retire = 1'b1;
            retire_idx = head_idx;
        end else if (entry_valid_q[head_idx + IDX_W'(1)] && entry_done_q[head_idx + IDX_W'(1)]) begin
            can_retire = 1'b1;
            retire_idx = head_idx + IDX_W'(1);
        end
`else
        if (!token_lost_q && !inject_lost_token_i &&
            entry_valid_q[head_idx] && entry_done_q[head_idx] &&
            (entry_seq_q[head_idx] == head_seq_q)) begin
            can_retire = 1'b1;
            retire_idx = head_idx;
        end
`endif
    end

    assign retire_valid_o   = can_retire;
    assign retire_trap_o    = can_retire && entry_fault_q[retire_idx];
    assign retire_seq_o     = can_retire ? entry_seq_q[retire_idx]   : {SEQ_W{1'b0}};
    assign retire_seg_o     = can_retire ? entry_seg_q[retire_idx]   : 2'd0;
    assign retire_pc_o      = can_retire ? entry_pc_q[retire_idx]    : 64'd0;
    assign retire_rd_o      = can_retire ? entry_rd_q[retire_idx]    : 5'd0;
    assign retire_value_o   = (can_retire && !entry_fault_q[retire_idx]) ? entry_val_q[retire_idx] : 64'd0;
    assign retire_cause_o   = (can_retire && entry_fault_q[retire_idx])  ? entry_cause_q[retire_idx] : 6'd0;
    assign seg_flush_mask_o = (can_retire && entry_fault_q[retire_idx])  ? {NUM_SEGMENTS{1'b1}} : {NUM_SEGMENTS{1'b0}};

    wire do_fault_flush_c = can_retire && entry_fault_q[retire_idx];
    wire do_alloc_c       = !do_fault_flush_c && alloc_valid_i && alloc_ready_o;
    wire do_retire_c      = !do_fault_flush_c && can_retire;

    // Dedicated unreset bulk payload array writes (Slang [RegisterHasNoReset] & SRAM friendly)
    always_ff @(posedge clk) begin
        if (comp_valid_i) begin
            for (int unsigned i = 0; i < TOTAL_CAP; i++) begin
`ifdef MOSAIC_DROB_MUTANT_TOKEN_WRAP_ALIAS
                if (entry_valid_q[i] && (entry_seq_q[i][IDX_W-1:0] == comp_seq_i[IDX_W-1:0])) begin
`else
                if (entry_valid_q[i] && (entry_seq_q[i] == comp_seq_i)) begin
`endif
                    entry_val_q[i]   <= comp_value_i;
                    entry_cause_q[i] <= comp_cause_i;
                end
            end
        end

        if (do_alloc_c) begin
            entry_seq_q[tail_idx]   <= tail_seq_q;
            entry_seg_q[tail_idx]   <= alloc_seg_i;
            entry_pc_q[tail_idx]    <= alloc_pc_i;
            entry_rd_q[tail_idx]    <= alloc_rd_i;
            entry_val_q[tail_idx]   <= 64'd0;
            entry_cause_q[tail_idx] <= 6'd0;
        end
    end

    // Compact control state with reset
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head_seq_q    <= {SEQ_W{1'b0}};
            tail_seq_q    <= {SEQ_W{1'b0}};
            count_q       <= {CNT_W{1'b0}};
            token_lost_q  <= 1'b0;
            entry_valid_q <= {TOTAL_CAP{1'b0}};
            entry_done_q  <= {TOTAL_CAP{1'b0}};
            entry_fault_q <= {TOTAL_CAP{1'b0}};
        end else begin
            if (inject_lost_token_i) begin
                token_lost_q <= 1'b1;
            end else if (recover_token_i) begin
                token_lost_q <= 1'b0;
            end

            // Match completion by full sequence number (or low IDX_W bits under wrap mutant)
            if (comp_valid_i) begin
                for (int unsigned i = 0; i < TOTAL_CAP; i++) begin
`ifdef MOSAIC_DROB_MUTANT_TOKEN_WRAP_ALIAS
                    if (entry_valid_q[i] && (entry_seq_q[i][IDX_W-1:0] == comp_seq_i[IDX_W-1:0])) begin
`else
                    if (entry_valid_q[i] && (entry_seq_q[i] == comp_seq_i)) begin
`endif
                        entry_done_q[i]  <= 1'b1;
                        entry_fault_q[i] <= comp_fault_i;
                    end
                end
            end

            if (do_fault_flush_c) begin
                // Oldest instruction faulted: flush all younger segments and align tail to head+1
                entry_valid_q <= {TOTAL_CAP{1'b0}};
                entry_done_q  <= {TOTAL_CAP{1'b0}};
                entry_fault_q <= {TOTAL_CAP{1'b0}};
                head_seq_q    <= entry_seq_q[retire_idx] + SEQ_W'(1);
                tail_seq_q    <= entry_seq_q[retire_idx] + SEQ_W'(1);
                count_q       <= {CNT_W{1'b0}};
            end else begin
                if (do_alloc_c) begin
                    entry_valid_q[tail_idx] <= 1'b1;
                    entry_done_q[tail_idx]  <= 1'b0;
                    entry_fault_q[tail_idx] <= 1'b0;
                    tail_seq_q              <= tail_seq_q + SEQ_W'(1);
                end

                if (do_retire_c) begin
                    entry_valid_q[retire_idx] <= 1'b0;
                    entry_done_q[retire_idx]  <= 1'b0;
                    head_seq_q                <= head_seq_q + SEQ_W'(1);
                end

                if (do_alloc_c && !do_retire_c) begin
                    count_q <= count_q + CNT_W'(1);
                end else if (!do_alloc_c && do_retire_c) begin
                    count_q <= count_q - CNT_W'(1);
                end
            end
        end
    end

endmodule
