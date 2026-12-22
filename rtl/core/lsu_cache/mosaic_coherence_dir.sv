// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-065: Shared memory serialization and directory-backed L1 coherence controller.
// Tracks per-64B-line MSI/MESI ownership, sharer bitmasks, transient invalidation/writeback
// states, monotonic line versions, atomic RMW serialization, external DMA coherence, and LLB
// invalidation hooks.

module mosaic_coherence_dir #(
    parameter int unsigned NUM_LINES  = 8,
    parameter int unsigned LINE_WORDS = 8
) (
    input  logic         clk,
    input  logic         rst_n,

    // Request interface (from Hart 0, Hart 1, or external DMA agent)
    input  logic         req_valid_i,
    output logic         req_ready_o,
    input  logic         req_hart_i,
    input  logic [2:0]   req_op_i,      // 0=GETS, 1=GETM, 2=AMO_ADD, 3=DMA_WRITE, 4=EVICT_WB
    input  logic [63:0]  req_addr_i,
    input  logic [63:0]  req_wdata_i,
    input  logic [7:0]   req_wstrb_i,

    // Snoop / invalidation channel to private L1s
    output logic         snoop_inv_valid_o,
    output logic [1:0]   snoop_inv_targets_o,
    output logic         snoop_need_wb_o,
    output logic [63:0]  snoop_inv_addr_o,
    input  logic         snoop_ack_i,
    input  logic         snoop_wb_valid_i,
    input  logic [2:0]   snoop_wb_word_idx_i,
    input  logic [63:0]  snoop_wb_data_i,

    // LLB clean-copy invalidation hook
    output logic         llb_inv_valid_o,
    output logic [63:0]  llb_inv_addr_o,

    // Completion / response channel
    output logic         resp_valid_o,
    output logic         resp_hart_o,
    output logic [2:0]   resp_op_o,
    output logic [63:0]  resp_addr_o,
    output logic [63:0]  resp_rdata_o,
    output logic [15:0]  resp_version_o,
    output logic [1:0]   resp_state_o,
    output logic [1:0]   resp_sharers_o,
    output logic         resp_owner_o,
    output logic         resp_dirty_o,
    output logic         transient_busy_o
);

    localparam logic [1:0] COH_I      = 2'd0;
    localparam logic [1:0] COH_S      = 2'd1;
    localparam logic [1:0] COH_M      = 2'd2;
    localparam logic [1:0] COH_TR_INV = 2'd3;

    localparam logic [2:0] OP_GETS      = 3'd0;
    localparam logic [2:0] OP_GETM      = 3'd1;
    localparam logic [2:0] OP_AMO_ADD   = 3'd2;
    localparam logic [2:0] OP_DMA_WRITE = 3'd3;
    localparam logic [2:0] OP_EVICT_WB  = 3'd4;

    localparam int unsigned IDX_W = (NUM_LINES > 1) ? $clog2(NUM_LINES) : 1;

    logic                 line_valid_q   [0:NUM_LINES-1];
    logic [57:0]          line_tag_q     [0:NUM_LINES-1];
    logic [1:0]           line_state_q   [0:NUM_LINES-1];
    logic [1:0]           line_sharers_q [0:NUM_LINES-1];
    logic                 line_owner_q   [0:NUM_LINES-1];
    logic                 line_dirty_q   [0:NUM_LINES-1];
    logic [15:0]          line_version_q [0:NUM_LINES-1];
    logic [63:0]          line_data_q    [0:NUM_LINES-1][0:LINE_WORDS-1];

    // Pending transient request state
    logic                 pend_valid_q;
    logic                 pend_hart_q;
    logic [2:0]           pend_op_q;
    logic [63:0]          pend_addr_q;
    logic [63:0]          pend_wdata_q;
    logic [7:0]           pend_wstrb_q;
    logic [IDX_W-1:0]     pend_idx_q;
    logic [1:0]           pend_inv_targets_q;
    logic                 pend_need_wb_q;

    wire [IDX_W-1:0] req_idx      = req_addr_i[6 +: IDX_W];
    wire [57:0]      req_tag      = req_addr_i[63:6];
    wire [2:0]       req_word_idx = req_addr_i[5:3];

    wire [2:0]       pend_word_idx = pend_addr_q[5:3];
    wire [57:0]      pend_tag      = pend_addr_q[63:6];

    assign req_ready_o      = !pend_valid_q;
    assign transient_busy_o = pend_valid_q;

    assign snoop_inv_valid_o   = pend_valid_q;
    assign snoop_inv_targets_o = pend_inv_targets_q;
    assign snoop_need_wb_o     = pend_need_wb_q;
    assign snoop_inv_addr_o    = {pend_addr_q[63:6], 6'b0};

    function automatic logic [63:0] apply_wstrb(
        input logic [63:0] old_val,
        input logic [63:0] new_val,
        input logic [7:0]  wstrb
    );
        logic [63:0] res;
        res = old_val;
        for (int b = 0; b < 8; b++) begin
            if (wstrb[b]) begin
                res[b*8 +: 8] = new_val[b*8 +: 8];
            end
        end
        apply_wstrb = res;
    endfunction

    // Determine whether incoming request requires a snoop/invalidation round-trip
    logic       need_snoop;
    logic [1:0] snoop_targets;
    logic       snoop_need_wb;
    wire  [1:0] req_hart_mask   = req_hart_i ? 2'b10 : 2'b01;
    wire  [1:0] other_hart_mask = req_hart_i ? 2'b01 : 2'b10;

    always_comb begin
        need_snoop    = 1'b0;
        snoop_targets = 2'b00;
        snoop_need_wb = 1'b0;

        if (line_valid_q[req_idx] && (line_tag_q[req_idx] == req_tag)) begin
            unique case (req_op_i)
                OP_GETS: begin
                    if (line_state_q[req_idx] == COH_M && (line_owner_q[req_idx] != req_hart_i)) begin
                        need_snoop    = 1'b1;
                        snoop_targets = other_hart_mask;
                        snoop_need_wb = 1'b1;
                    end
                end
                OP_GETM, OP_AMO_ADD: begin
                    if ((line_sharers_q[req_idx] & other_hart_mask) != 2'b00 ||
                        (line_state_q[req_idx] == COH_M && (line_owner_q[req_idx] != req_hart_i))) begin
                        need_snoop    = 1'b1;
                        snoop_targets = (line_sharers_q[req_idx] & other_hart_mask) |
                                        ((line_state_q[req_idx] == COH_M && (line_owner_q[req_idx] != req_hart_i)) ? other_hart_mask : 2'b00);
                        snoop_need_wb = (line_state_q[req_idx] == COH_M && (line_owner_q[req_idx] != req_hart_i));
                    end
                end
                OP_DMA_WRITE: begin
                    if (line_sharers_q[req_idx] != 2'b00 || line_state_q[req_idx] == COH_M) begin
`ifdef MOSAIC_COH_MUTANT_DMA_NO_INV
                        need_snoop    = 1'b0;
                        snoop_targets = 2'b00;
                        snoop_need_wb = 1'b0;
`else
                        need_snoop    = 1'b1;
                        snoop_targets = line_sharers_q[req_idx] |
                                        ((line_state_q[req_idx] == COH_M) ? (line_owner_q[req_idx] ? 2'b10 : 2'b01) : 2'b00);
                        snoop_need_wb = (line_state_q[req_idx] == COH_M);
`endif
                    end
                end
                default: begin
                    need_snoop    = 1'b0;
                    snoop_targets = 2'b00;
                    snoop_need_wb = 1'b0;
                end
            endcase
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pend_valid_q       <= 1'b0;
            pend_hart_q        <= 1'b0;
            pend_op_q          <= 3'd0;
            pend_addr_q        <= 64'd0;
            pend_wdata_q       <= 64'd0;
            pend_wstrb_q       <= 8'd0;
            pend_idx_q         <= '0;
            pend_inv_targets_q <= 2'b00;
            pend_need_wb_q     <= 1'b0;

            llb_inv_valid_o    <= 1'b0;
            llb_inv_addr_o     <= 64'd0;

            resp_valid_o       <= 1'b0;
            resp_hart_o        <= 1'b0;
            resp_op_o          <= 3'd0;
            resp_addr_o        <= 64'd0;
            resp_rdata_o       <= 64'd0;
            resp_version_o     <= 16'd0;
            resp_state_o       <= COH_I;
            resp_sharers_o     <= 2'b00;
            resp_owner_o       <= 1'b0;
            resp_dirty_o       <= 1'b0;

            for (int i = 0; i < NUM_LINES; i++) begin
                line_valid_q[i]   <= 1'b0;
                line_tag_q[i]     <= 58'd0;
                line_state_q[i]   <= COH_I;
                line_sharers_q[i] <= 2'b00;
                line_owner_q[i]   <= 1'b0;
                line_dirty_q[i]   <= 1'b0;
                line_version_q[i] <= 16'd0;
                for (int w = 0; w < LINE_WORDS; w++) begin
                    line_data_q[i][w] <= 64'd0;
                end
            end
        end else begin
            llb_inv_valid_o <= 1'b0;
            resp_valid_o    <= 1'b0;

            if (pend_valid_q) begin
                // Waiting for snoop acknowledgement
`ifdef MOSAIC_COH_MUTANT_SKIP_INV_ACK
                if (1'b1) begin
`else
                if (snoop_ack_i) begin
`endif
                    logic [63:0] base_word;
                    base_word = line_data_q[pend_idx_q][pend_word_idx];

                    // Merge dirty writeback from previous owner if provided
`ifndef MOSAIC_COH_MUTANT_STALE_DIRTY
                    if (snoop_wb_valid_i) begin
                        line_data_q[pend_idx_q][snoop_wb_word_idx_i] <= snoop_wb_data_i;
                        if (snoop_wb_word_idx_i == pend_word_idx) begin
                            base_word = snoop_wb_data_i;
                        end
                    end
`endif
                    pend_valid_q    <= 1'b0;
                    llb_inv_valid_o <= 1'b1;
                    llb_inv_addr_o  <= {pend_addr_q[63:6], 6'b0};

                    resp_valid_o    <= 1'b1;
                    resp_hart_o     <= pend_hart_q;
                    resp_op_o       <= pend_op_q;
                    resp_addr_o     <= pend_addr_q;

                    unique case (pend_op_q)
                        OP_GETS: begin
                            line_state_q[pend_idx_q]   <= COH_S;
                            line_sharers_q[pend_idx_q] <= line_sharers_q[pend_idx_q] | (pend_hart_q ? 2'b10 : 2'b01);
                            line_dirty_q[pend_idx_q]   <= 1'b0;
                            if (snoop_wb_valid_i) begin
                                line_version_q[pend_idx_q] <= line_version_q[pend_idx_q] + 16'd1;
                            end
                            resp_rdata_o   <= base_word;
                            resp_version_o <= snoop_wb_valid_i ? (line_version_q[pend_idx_q] + 16'd1) : line_version_q[pend_idx_q];
                            resp_state_o   <= COH_S;
                            resp_sharers_o <= line_sharers_q[pend_idx_q] | (pend_hart_q ? 2'b10 : 2'b01);
                            resp_owner_o   <= line_owner_q[pend_idx_q];
                            resp_dirty_o   <= 1'b0;
                        end
                        OP_GETM: begin
                            logic [63:0] new_word;
                            new_word = apply_wstrb(base_word, pend_wdata_q, pend_wstrb_q);
                            line_data_q[pend_idx_q][pend_word_idx] <= new_word;
                            line_state_q[pend_idx_q]               <= COH_M;
                            line_sharers_q[pend_idx_q]             <= pend_hart_q ? 2'b10 : 2'b01;
                            line_owner_q[pend_idx_q]               <= pend_hart_q;
                            line_dirty_q[pend_idx_q]               <= 1'b1;
                            line_version_q[pend_idx_q]             <= line_version_q[pend_idx_q] + 16'd1;
                            resp_rdata_o   <= new_word;
                            resp_version_o <= line_version_q[pend_idx_q] + 16'd1;
                            resp_state_o   <= COH_M;
                            resp_sharers_o <= pend_hart_q ? 2'b10 : 2'b01;
                            resp_owner_o   <= pend_hart_q;
                            resp_dirty_o   <= 1'b1;
                        end
                        OP_AMO_ADD: begin
                            logic [63:0] sum_word;
                            sum_word = base_word + pend_wdata_q;
                            line_data_q[pend_idx_q][pend_word_idx] <= sum_word;
                            line_state_q[pend_idx_q]               <= COH_M;
                            line_sharers_q[pend_idx_q]             <= pend_hart_q ? 2'b10 : 2'b01;
                            line_owner_q[pend_idx_q]               <= pend_hart_q;
                            line_dirty_q[pend_idx_q]               <= 1'b1;
                            line_version_q[pend_idx_q]             <= line_version_q[pend_idx_q] + 16'd1;
                            resp_rdata_o   <= base_word;
                            resp_version_o <= line_version_q[pend_idx_q] + 16'd1;
                            resp_state_o   <= COH_M;
                            resp_sharers_o <= pend_hart_q ? 2'b10 : 2'b01;
                            resp_owner_o   <= pend_hart_q;
                            resp_dirty_o   <= 1'b1;
                        end
                        OP_DMA_WRITE: begin
                            logic [63:0] dma_word;
                            dma_word = apply_wstrb(base_word, pend_wdata_q, pend_wstrb_q);
                            line_data_q[pend_idx_q][pend_word_idx] <= dma_word;
                            line_valid_q[pend_idx_q]               <= 1'b1;
                            line_tag_q[pend_idx_q]                 <= pend_tag;
                            line_state_q[pend_idx_q]               <= COH_S;
                            line_sharers_q[pend_idx_q]             <= 2'b00;
                            line_dirty_q[pend_idx_q]               <= 1'b0;
                            line_version_q[pend_idx_q]             <= line_version_q[pend_idx_q] + 16'd1;
                            resp_rdata_o   <= dma_word;
                            resp_version_o <= line_version_q[pend_idx_q] + 16'd1;
                            resp_state_o   <= COH_S;
                            resp_sharers_o <= 2'b00;
                            resp_owner_o   <= 1'b0;
                            resp_dirty_o   <= 1'b0;
                        end
                        default: ;
                    endcase
                end
            end else if (req_valid_i) begin
                // Allocate or replace line if not valid or tag mismatch
                if (!line_valid_q[req_idx] || (line_tag_q[req_idx] != req_tag)) begin
                    line_valid_q[req_idx]   <= 1'b1;
                    line_tag_q[req_idx]     <= req_tag;
                    line_version_q[req_idx] <= line_version_q[req_idx] + 16'd1;
                    for (int w = 0; w < LINE_WORDS; w++) begin
                        if (w[2:0] != req_word_idx) begin
                            line_data_q[req_idx][w] <= 64'd0;
                        end
                    end
                    unique case (req_op_i)
                        OP_GETS: begin
                            line_data_q[req_idx][req_word_idx] <= 64'd0;
                            line_state_q[req_idx]              <= COH_S;
                            line_sharers_q[req_idx]            <= req_hart_mask;
                            line_owner_q[req_idx]              <= 1'b0;
                            line_dirty_q[req_idx]              <= 1'b0;
                            resp_valid_o                       <= 1'b1;
                            resp_hart_o                        <= req_hart_i;
                            resp_op_o                          <= req_op_i;
                            resp_addr_o                        <= req_addr_i;
                            resp_rdata_o                       <= 64'd0;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_S;
                            resp_sharers_o                     <= req_hart_mask;
                            resp_owner_o                       <= 1'b0;
                            resp_dirty_o                       <= 1'b0;
                        end
                        OP_GETM: begin
                            logic [63:0] nw;
                            nw = apply_wstrb(64'd0, req_wdata_i, req_wstrb_i);
                            line_data_q[req_idx][req_word_idx] <= nw;
                            line_state_q[req_idx]              <= COH_M;
                            line_sharers_q[req_idx]            <= req_hart_mask;
                            line_owner_q[req_idx]              <= req_hart_i;
                            line_dirty_q[req_idx]              <= 1'b1;
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
                            resp_valid_o                       <= 1'b1;
                            resp_hart_o                        <= req_hart_i;
                            resp_op_o                          <= req_op_i;
                            resp_addr_o                        <= req_addr_i;
                            resp_rdata_o                       <= nw;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_M;
                            resp_sharers_o                     <= req_hart_mask;
                            resp_owner_o                       <= req_hart_i;
                            resp_dirty_o                       <= 1'b1;
                        end
                        OP_AMO_ADD: begin
                            line_data_q[req_idx][req_word_idx] <= req_wdata_i;
                            line_state_q[req_idx]              <= COH_M;
                            line_sharers_q[req_idx]            <= req_hart_mask;
                            line_owner_q[req_idx]              <= req_hart_i;
                            line_dirty_q[req_idx]              <= 1'b1;
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
                            resp_valid_o                       <= 1'b1;
                            resp_hart_o                        <= req_hart_i;
                            resp_op_o                          <= req_op_i;
                            resp_addr_o                        <= req_addr_i;
                            resp_rdata_o                       <= 64'd0;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_M;
                            resp_sharers_o                     <= req_hart_mask;
                            resp_owner_o                       <= req_hart_i;
                            resp_dirty_o                       <= 1'b1;
                        end
                        default: begin
                            logic [63:0] dw;
                            dw = apply_wstrb(64'd0, req_wdata_i, req_wstrb_i);
                            line_data_q[req_idx][req_word_idx] <= dw;
                            line_state_q[req_idx]              <= COH_S;
                            line_sharers_q[req_idx]            <= 2'b00;
                            line_owner_q[req_idx]              <= 1'b0;
                            line_dirty_q[req_idx]              <= 1'b0;
`ifdef MOSAIC_COH_MUTANT_DMA_NO_INV
                            if (req_op_i != OP_DMA_WRITE) begin
                                llb_inv_valid_o                <= 1'b1;
                                llb_inv_addr_o                 <= {req_addr_i[63:6], 6'b0};
                            end
`else
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
`endif
                            resp_valid_o                       <= 1'b1;
                            resp_hart_o                        <= req_hart_i;
                            resp_op_o                          <= req_op_i;
                            resp_addr_o                        <= req_addr_i;
                            resp_rdata_o                       <= dw;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_S;
                            resp_sharers_o                     <= 2'b00;
                            resp_owner_o                       <= 1'b0;
                            resp_dirty_o                       <= 1'b0;
                        end
                    endcase
                end else if (need_snoop) begin
                    // Enter transient invalidation/writeback wait state
                    pend_valid_q          <= 1'b1;
                    pend_hart_q           <= req_hart_i;
                    pend_op_q             <= req_op_i;
                    pend_addr_q           <= req_addr_i;
                    pend_wdata_q          <= req_wdata_i;
                    pend_wstrb_q          <= req_wstrb_i;
                    pend_idx_q            <= req_idx;
                    pend_inv_targets_q    <= snoop_targets;
                    pend_need_wb_q        <= snoop_need_wb;
                    line_state_q[req_idx] <= COH_TR_INV;
                end else begin
                    // Fast hit path (no conflicting sharer/owner)
                    resp_valid_o <= 1'b1;
                    resp_hart_o  <= req_hart_i;
                    resp_op_o    <= req_op_i;
                    resp_addr_o  <= req_addr_i;

                    unique case (req_op_i)
                        OP_GETS: begin
                            logic [1:0] next_sh;
                            next_sh = line_sharers_q[req_idx] | req_hart_mask;
                            if (line_state_q[req_idx] != COH_M) begin
                                line_state_q[req_idx] <= COH_S;
                            end
                            line_sharers_q[req_idx] <= next_sh;
                            resp_rdata_o            <= line_data_q[req_idx][req_word_idx];
                            resp_version_o          <= line_version_q[req_idx];
                            resp_state_o            <= (line_state_q[req_idx] == COH_M) ? COH_M : COH_S;
                            resp_sharers_o          <= next_sh;
                            resp_owner_o            <= line_owner_q[req_idx];
                            resp_dirty_o            <= line_dirty_q[req_idx];
                        end
                        OP_GETM: begin
                            logic [63:0] nw;
                            nw = apply_wstrb(line_data_q[req_idx][req_word_idx], req_wdata_i, req_wstrb_i);
                            line_data_q[req_idx][req_word_idx] <= nw;
                            line_state_q[req_idx]              <= COH_M;
                            line_sharers_q[req_idx]            <= req_hart_mask;
                            line_owner_q[req_idx]              <= req_hart_i;
                            line_dirty_q[req_idx]              <= 1'b1;
                            line_version_q[req_idx]            <= line_version_q[req_idx] + 16'd1;
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
                            resp_rdata_o                       <= nw;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_M;
                            resp_sharers_o                     <= req_hart_mask;
                            resp_owner_o                       <= req_hart_i;
                            resp_dirty_o                       <= 1'b1;
                        end
                        OP_AMO_ADD: begin
                            logic [63:0] old_w, sum_w;
                            old_w = line_data_q[req_idx][req_word_idx];
                            sum_w = old_w + req_wdata_i;
                            line_data_q[req_idx][req_word_idx] <= sum_w;
                            line_state_q[req_idx]              <= COH_M;
                            line_sharers_q[req_idx]            <= req_hart_mask;
                            line_owner_q[req_idx]              <= req_hart_i;
                            line_dirty_q[req_idx]              <= 1'b1;
                            line_version_q[req_idx]            <= line_version_q[req_idx] + 16'd1;
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
                            resp_rdata_o                       <= old_w;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_M;
                            resp_sharers_o                     <= req_hart_mask;
                            resp_owner_o                       <= req_hart_i;
                            resp_dirty_o                       <= 1'b1;
                        end
                        OP_DMA_WRITE: begin
                            logic [63:0] dw;
                            dw = apply_wstrb(line_data_q[req_idx][req_word_idx], req_wdata_i, req_wstrb_i);
                            line_data_q[req_idx][req_word_idx] <= dw;
                            line_state_q[req_idx]              <= COH_S;
                            line_sharers_q[req_idx]            <= 2'b00;
                            line_dirty_q[req_idx]              <= 1'b0;
                            line_version_q[req_idx]            <= line_version_q[req_idx] + 16'd1;
`ifndef MOSAIC_COH_MUTANT_DMA_NO_INV
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
`endif
                            resp_rdata_o                       <= dw;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_S;
                            resp_sharers_o                     <= 2'b00;
                            resp_owner_o                       <= 1'b0;
                            resp_dirty_o                       <= 1'b0;
                        end
                        OP_EVICT_WB: begin
                            logic [63:0] ew;
                            ew = apply_wstrb(line_data_q[req_idx][req_word_idx], req_wdata_i, req_wstrb_i);
                            line_data_q[req_idx][req_word_idx] <= ew;
                            line_state_q[req_idx]              <= COH_S;
                            line_sharers_q[req_idx]            <= line_sharers_q[req_idx] & ~req_hart_mask;
                            line_dirty_q[req_idx]              <= 1'b0;
                            line_version_q[req_idx]            <= line_version_q[req_idx] + 16'd1;
                            llb_inv_valid_o                    <= 1'b1;
                            llb_inv_addr_o                     <= {req_addr_i[63:6], 6'b0};
                            resp_rdata_o                       <= ew;
                            resp_version_o                     <= line_version_q[req_idx] + 16'd1;
                            resp_state_o                       <= COH_S;
                            resp_sharers_o                     <= line_sharers_q[req_idx] & ~req_hart_mask;
                            resp_owner_o                       <= 1'b0;
                            resp_dirty_o                       <= 1'b0;
                        end
                        default: ;
                    endcase
                end
            end
        end
    end

endmodule
