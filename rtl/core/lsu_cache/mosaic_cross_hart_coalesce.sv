// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-070: Restricted cross-hart load coalescer.
// Merges only ordinary cacheable normal-memory loads at a common legal RVWMO observation point
// after per-hart translation/PMA/permission checks. Excludes MMIO, AMO, LR/SC, and fences;
// preserves independent per-hart byte offsets/masks, fault contexts, and squash/cancel;
// invalidates/splits when an intervening store, AMO, fence, or snoop occurs.

module mosaic_cross_hart_coalesce #(
    parameter int unsigned NUM_HARTS = 4
) (
    input  logic                        clk,
    input  logic                        rst_n,

    input  logic                        coalesce_enable_i,

    // Intervening store / AMO / fence / snoop invalidation on current cycle
    input  logic                        intervening_write_valid_i,
    input  logic [63:0]                 intervening_write_paddr_i,
    input  logic                        intervening_fence_i,

    // Per-hart load requests (post-translation physical address + permission verdict)
    input  logic [NUM_HARTS-1:0]        req_valid_i,
    input  logic [NUM_HARTS-1:0]        req_squash_i,
    input  logic [NUM_HARTS*64-1:0]     req_paddr_vec_i,
    input  logic [NUM_HARTS*3-1:0]      req_size_vec_i,     // 0=1B,1=2B,2=4B,3=8B
    input  logic [NUM_HARTS-1:0]        req_is_mmio_i,
    input  logic [NUM_HARTS-1:0]        req_is_amo_lrsc_i,
    input  logic [NUM_HARTS-1:0]        req_perm_ok_i,
    input  logic [NUM_HARTS*16-1:0]     req_order_epoch_vec_i,

    // Backing cache line data (8 x 64-bit words = 512 bits for the leader's 64B line)
    input  logic [511:0]                line_data_i,
    input  logic [15:0]                 line_version_i,

    // Outputs
    output logic                        leader_valid_o,
    output logic [1:0]                  leader_hart_o,
    output logic [63:0]                 leader_line_paddr_o,
    output logic [NUM_HARTS-1:0]        coalesced_mask_o,
    output logic [NUM_HARTS-1:0]        unmerged_mask_o,
    output logic [NUM_HARTS-1:0]        resp_valid_o,
    output logic [NUM_HARTS-1:0]        resp_fault_o,
    output logic [NUM_HARTS*64-1:0]     resp_rdata_vec_o,
    output logic [NUM_HARTS*16-1:0]     resp_version_vec_o,
    output logic [15:0]                 phys_tx_count_o,
    output logic [15:0]                 saved_tx_count_o
);

    // Select leader: lowest-numbered hart with a valid, non-squashed, eligible cacheable load
    logic [1:0]  leader_idx;
    logic        leader_found;
    logic [57:0] leader_line_tag;
    logic [15:0] leader_epoch;

    always_comb begin
        leader_idx      = 2'd0;
        leader_found    = 1'b0;
        leader_line_tag = 58'd0;
        leader_epoch    = 16'd0;
        for (int h = 0; h < NUM_HARTS; h++) begin
            logic elig_h;
`ifdef MOSAIC_XCOALESCE_MUTANT_MERGE_MMIO
            elig_h = req_valid_i[h] && !req_squash_i[h] && req_perm_ok_i[h];
`elsif MOSAIC_XCOALESCE_MUTANT_IGNORE_PERM
            elig_h = req_valid_i[h] && !req_squash_i[h] && !req_is_mmio_i[h] && !req_is_amo_lrsc_i[h];
`else
            elig_h = req_valid_i[h] && !req_squash_i[h] && req_perm_ok_i[h] &&
                     !req_is_mmio_i[h] && !req_is_amo_lrsc_i[h];
`endif
            if (!leader_found && elig_h) begin
                leader_idx      = h[1:0];
                leader_found    = 1'b1;
                leader_line_tag = req_paddr_vec_i[h*64 + 6 +: 58];
                leader_epoch    = req_order_epoch_vec_i[h*16 +: 16];
            end
        end
    end

    wire same_line_intervening = intervening_write_valid_i &&
                                 (intervening_write_paddr_i[63:6] == leader_line_tag);
`ifdef MOSAIC_XCOALESCE_MUTANT_STALE_AFTER_STORE
    wire barrier_blocks_merge  = 1'b0;
`else
    wire barrier_blocks_merge  = same_line_intervening || intervening_fence_i;
`endif

    logic [NUM_HARTS-1:0] coal_mask_c;
    logic [NUM_HARTS-1:0] unmerged_mask_c;
    logic [2:0]           coal_cnt_c;
    logic [2:0]           unmerged_cnt_c;

    logic [NUM_HARTS-1:0] same_line_c;
    logic [NUM_HARTS-1:0] same_epoch_c;
    logic [NUM_HARTS-1:0] elig_c;

    always_comb begin
        coal_mask_c     = '0;
        unmerged_mask_c = '0;
        coal_cnt_c      = 3'd0;
        unmerged_cnt_c  = 3'd0;
        same_line_c     = '0;
        same_epoch_c    = '0;
        elig_c          = '0;

        for (int h = 0; h < NUM_HARTS; h++) begin
            if (req_valid_i[h] && !req_squash_i[h]) begin
                same_line_c[h]  = (req_paddr_vec_i[h*64 + 6 +: 58] == leader_line_tag);
                same_epoch_c[h] = (req_order_epoch_vec_i[h*16 +: 16] == leader_epoch);
`ifdef MOSAIC_XCOALESCE_MUTANT_MERGE_MMIO
                elig_c[h] = req_perm_ok_i[h];
`elsif MOSAIC_XCOALESCE_MUTANT_IGNORE_PERM
                elig_c[h] = !req_is_mmio_i[h] && !req_is_amo_lrsc_i[h];
`else
                elig_c[h] = req_perm_ok_i[h] && !req_is_mmio_i[h] && !req_is_amo_lrsc_i[h];
`endif
                if (leader_found && (h[1:0] == leader_idx)) begin
                    coal_mask_c[h] = 1'b1;
                    coal_cnt_c     = coal_cnt_c + 3'd1;
                end else if (coalesce_enable_i && leader_found && !barrier_blocks_merge &&
                             elig_c[h] && same_line_c[h] && same_epoch_c[h]) begin
                    coal_mask_c[h] = 1'b1;
                    coal_cnt_c     = coal_cnt_c + 3'd1;
                end else if (req_perm_ok_i[h]) begin
                    unmerged_mask_c[h] = 1'b1;
                    unmerged_cnt_c     = unmerged_cnt_c + 3'd1;
                end
            end
        end
    end

    function automatic logic [63:0] extract_subword(
        input logic [63:0] word,
        input logic [2:0]  byte_off,
        input logic [2:0]  sz
    );
        logic [63:0] shifted;
        shifted = word >> (byte_off * 8);
        unique case (sz)
            3'd0: return {56'd0, shifted[7:0]};
            3'd1: return {48'd0, shifted[15:0]};
            3'd2: return {32'd0, shifted[31:0]};
            default: return shifted;
        endcase
    endfunction

    logic                        leader_valid_q;
    logic [1:0]                  leader_hart_q;
    logic [63:0]                 leader_paddr_q;
    logic [NUM_HARTS-1:0]        coal_mask_q;
    logic [NUM_HARTS-1:0]        unmerged_mask_q;
    logic [NUM_HARTS-1:0]        resp_valid_q;
    logic [NUM_HARTS-1:0]        resp_fault_q;
    logic [NUM_HARTS*64-1:0]     resp_rdata_q;
    logic [NUM_HARTS*16-1:0]     resp_ver_q;
    logic [15:0]                 phys_tx_q;
    logic [15:0]                 saved_tx_q;

    assign leader_valid_o      = leader_valid_q;
    assign leader_hart_o       = leader_hart_q;
    assign leader_line_paddr_o = leader_paddr_q;
    assign coalesced_mask_o    = coal_mask_q;
    assign unmerged_mask_o     = unmerged_mask_q;
    assign resp_valid_o        = resp_valid_q;
    assign resp_fault_o        = resp_fault_q;
    assign resp_rdata_vec_o    = resp_rdata_q;
    assign resp_version_vec_o  = resp_ver_q;
    assign phys_tx_count_o     = phys_tx_q;
    assign saved_tx_count_o    = saved_tx_q;

    wire _unused_paddr_low = ^(intervening_write_paddr_i[5:0]);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            leader_valid_q  <= 1'b0;
            leader_hart_q   <= 2'd0;
            leader_paddr_q  <= 64'd0;
            coal_mask_q     <= '0;
            unmerged_mask_q <= '0;
            resp_valid_q    <= '0;
            resp_fault_q    <= '0;
            resp_rdata_q    <= '0;
            resp_ver_q      <= '0;
            phys_tx_q       <= 16'd0;
            saved_tx_q      <= 16'd0;
        end else begin
            leader_valid_q  <= leader_found;
            leader_hart_q   <= leader_idx;
            leader_paddr_q  <= {leader_line_tag, 6'b0};
            coal_mask_q     <= coal_mask_c;
            unmerged_mask_q <= unmerged_mask_c;

            if (leader_found) begin
                phys_tx_q  <= phys_tx_q + 16'd1 + {13'd0, unmerged_cnt_c};
                if (coal_cnt_c > 3'd1) begin
                    saved_tx_q <= saved_tx_q + {13'd0, (coal_cnt_c - 3'd1)};
                end
            end else begin
                phys_tx_q  <= phys_tx_q + {13'd0, unmerged_cnt_c};
            end

            for (int h = 0; h < NUM_HARTS; h++) begin
                if (req_valid_i[h] && !req_squash_i[h]) begin
`ifdef MOSAIC_XCOALESCE_MUTANT_IGNORE_PERM
                    if (1'b0) begin
`else
                    if (!req_perm_ok_i[h]) begin
`endif
                        resp_valid_q[h]          <= 1'b0;
                        resp_fault_q[h]          <= 1'b1;
                        resp_rdata_q[h*64 +: 64] <= 64'd0;
                        resp_ver_q[h*16 +: 16]   <= 16'd0;
                    end else begin
                        logic [2:0] w_idx, b_off;
                        logic [63:0] raw_w;
                        w_idx = req_paddr_vec_i[h*64 + 3 +: 3];
                        b_off = req_paddr_vec_i[h*64 +: 3];
                        raw_w = line_data_i[w_idx*64 +: 64];

                        resp_valid_q[h]          <= 1'b1;
                        resp_fault_q[h]          <= 1'b0;
                        resp_rdata_q[h*64 +: 64] <= extract_subword(raw_w, b_off, req_size_vec_i[h*3 +: 3]);
                        resp_ver_q[h*16 +: 16]   <= line_version_i;
                    end
                end else begin
                    resp_valid_q[h]          <= 1'b0;
                    resp_fault_q[h]          <= 1'b0;
                    resp_rdata_q[h*64 +: 64] <= 64'd0;
                    resp_ver_q[h*16 +: 16]   <= 16'd0;
                end
            end
        end
    end

endmodule
