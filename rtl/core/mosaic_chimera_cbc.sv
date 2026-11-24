// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.3 L1 Generic Programmable Frontend:
// Symbolic Unrenamed Decoded-Template Cache (`mosaic_chimera_cbc`).
//
// Properties enforced:
//   * 32-entry (16-set x 2-way) set-associative symbolic template cache (I09):
//     NEVER stores physical PRF tags, ROB tags, or SpecEpoch.
//   * Exact tag match on {va_pc, asid, pack_hash, decode_epoch, mode_key,
//     phys_page, code_gen}.
//   * Mandatory live authorization (I10): hit requires exec_perm_ok_i == 1.
//   * Supports global inv_all_i and physical-page selective invalidation
//     (inv_page_valid_i, inv_phys_page_i) with inv_ack_o and same-cycle
//     refill suppression (I13/I15).
//   * Evolution 4: exports advisory mem_intent MPP hint on CBC hit.
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM
//   - MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE
//   - MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB

`resetall
`default_nettype none

module mosaic_chimera_cbc #(
    parameter int unsigned SETS = 16,
    parameter int unsigned WAYS = 2
) (
    input  logic        clk_i,
    input  logic        rst_n_i,

    // Lookup port (combinational hit)
    input  logic        lookup_valid_i,
    input  logic        lookup_is_spec_i,
    input  logic [63:0] va_pc_i,
    input  logic [15:0] asid_i,
    input  logic [31:0] pack_hash_i,
    input  logic [7:0]  decode_epoch_i,
    input  logic [7:0]  mode_key_i,
    input  logic [43:0] phys_page_i,
    input  logic [15:0] code_gen_i,
    input  logic        exec_perm_ok_i,

    output logic        hit_o,
    output logic [5:0]  template_id_o,
    output logic [4:0]  insn_len_o,
    output logic [63:0] field0_o,
    output logic [63:0] field1_o,
    output logic [63:0] field2_o,
    output logic [63:0] field3_o,

    // Evolution 4: Advisory MPP hint outputs on CBC hit
    output logic        mpp_hint_valid_o,
    output logic        mpp_hint_is_store_o,
    output logic [1:0]  mpp_hint_size_o,
    output logic [4:0]  mpp_hint_base_slot_o,
    output logic [63:0] mpp_hint_disp_o,

    // Refill port
    input  logic        refill_valid_i,
    input  logic [63:0] refill_va_pc_i,
    input  logic [15:0] refill_asid_i,
    input  logic [31:0] refill_pack_hash_i,
    input  logic [7:0]  refill_decode_epoch_i,
    input  logic [7:0]  refill_mode_key_i,
    input  logic [43:0] refill_phys_page_i,
    input  logic [15:0] refill_code_gen_i,
    input  logic        refill_exec_perm_ok_i,
    input  logic [5:0]  refill_template_id_i,
    input  logic [4:0]  refill_insn_len_i,
    input  logic [63:0] refill_field0_i,
    input  logic [63:0] refill_field1_i,
    input  logic [63:0] refill_field2_i,
    input  logic [63:0] refill_field3_i,
    input  logic        refill_mpp_valid_i,
    input  logic        refill_mpp_is_store_i,
    input  logic [1:0]  refill_mpp_size_i,
    input  logic [4:0]  refill_mpp_base_slot_i,
    input  logic [63:0] refill_mpp_disp_i,
    input  logic        refill_cross_page_i     = 1'b0,
    input  logic [43:0] refill_phys_page_hi_i   = 44'd0,

    // Invalidation & debug scrub observation interface
    input  logic        inv_all_i,
    input  logic        inv_page_valid_i,
    input  logic [43:0] inv_phys_page_i,
    input  logic [((SETS <= 1) ? 1 : $clog2(SETS))-1:0] dbg_set_i = '0,
    input  logic        dbg_way_i = 1'b0,
    output logic        inv_ack_o,

    // Counters & debug scrub state
    output logic [31:0] o_hit_ctr_o,
    output logic [31:0] o_miss_ctr_o,
    output logic [31:0] o_inv_ctr_o,
    output logic [31:0] o_scrub_ctr_o,
    output logic        dbg_valid_o,
    output logic [63:0] dbg_field0_o,
    output logic        hit_cross_page_o,
    output logic [43:0] hit_phys_page_hi_o,
    output logic [43:0] dbg_phys_page_o,
    output logic        dbg_cross_page_o,
    output logic [43:0] dbg_phys_page_hi_o
);

    localparam int unsigned SET_W = $clog2(SETS);

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM
    localparam logic MUT_SKIP_PERM = 1'b1;
`else
    localparam logic MUT_SKIP_PERM = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE
    localparam logic MUT_STALE_PAGE = 1'b1;
`else
    localparam logic MUT_STALE_PAGE = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_CBC_NO_SCRUB
    localparam logic MUT_NO_SCRUB = 1'b1;
`else
    localparam logic MUT_NO_SCRUB = 1'b0;
`endif

    // Metadata & payload storage [way][set]
    logic [SETS-1:0] valid_q [0:WAYS-1];
    logic [SETS-1:0] lru_q;

    logic [63:0] ent_va_pc_q      [0:WAYS-1][0:SETS-1];
    logic [15:0] ent_asid_q       [0:WAYS-1][0:SETS-1];
    logic [31:0] ent_pack_hash_q  [0:WAYS-1][0:SETS-1];
    logic [7:0]  ent_epoch_q      [0:WAYS-1][0:SETS-1];
    logic [7:0]  ent_mode_key_q   [0:WAYS-1][0:SETS-1];
    logic [43:0] ent_phys_page_q  [0:WAYS-1][0:SETS-1];
    logic        ent_cross_page_q [0:WAYS-1][0:SETS-1];
    logic [43:0] ent_phys_page_hi_q [0:WAYS-1][0:SETS-1];
    logic [15:0] ent_code_gen_q   [0:WAYS-1][0:SETS-1];

    logic [5:0]  ent_tpl_id_q     [0:WAYS-1][0:SETS-1];
    logic [4:0]  ent_insn_len_q   [0:WAYS-1][0:SETS-1];
    logic [63:0] ent_field0_q     [0:WAYS-1][0:SETS-1];
    logic [63:0] ent_field1_q     [0:WAYS-1][0:SETS-1];
    logic [63:0] ent_field2_q     [0:WAYS-1][0:SETS-1];
    logic [63:0] ent_field3_q     [0:WAYS-1][0:SETS-1];

    logic        ent_mpp_valid_q  [0:WAYS-1][0:SETS-1];
    logic        ent_mpp_store_q  [0:WAYS-1][0:SETS-1];
    logic [1:0]  ent_mpp_size_q   [0:WAYS-1][0:SETS-1];
    logic [4:0]  ent_mpp_slot_q   [0:WAYS-1][0:SETS-1];
    logic [63:0] ent_mpp_disp_q   [0:WAYS-1][0:SETS-1];

    logic        inv_ack_q;
    logic [31:0] hit_ctr_q;
    logic [31:0] miss_ctr_q;
    logic [31:0] inv_ctr_q;
    logic [31:0] scrub_ctr_q;

    logic [SET_W-1:0] lk_set_c;
    logic [SET_W-1:0] rf_set_c;
    assign lk_set_c = va_pc_i[SET_W-1:0] ^ va_pc_i[(2*SET_W)-1:SET_W];
    assign rf_set_c = refill_va_pc_i[SET_W-1:0] ^ refill_va_pc_i[(2*SET_W)-1:SET_W];

    // Combinational lookup & invalidation hazard check
    logic [WAYS-1:0] way_hit_c;
    logic [WAYS-1:0] rf_match_c;
    logic            hit_way_c;
    logic            perm_gate_c;
    logic            inv_block_lk_c;
    logic            inv_block_rf_c;
    logic            rf_victim_way_c;

    always_comb begin : comb_cbc_lookup
        logic cross_inv_v;

        way_hit_c       = {WAYS{1'b0}};
        hit_way_c       = 1'b0;
        hit_o           = 1'b0;
        template_id_o   = 6'd0;
        insn_len_o      = 5'd0;
        field0_o        = 64'd0;
        field1_o        = 64'd0;
        field2_o        = 64'd0;
        field3_o        = 64'd0;
        mpp_hint_valid_o     = 1'b0;
        mpp_hint_is_store_o  = 1'b0;
        mpp_hint_size_o      = 2'd0;
        mpp_hint_base_slot_o = 5'd0;
        mpp_hint_disp_o      = 64'd0;

        perm_gate_c    = MUT_SKIP_PERM ? 1'b1 : exec_perm_ok_i;
        inv_block_lk_c = inv_all_i ||
                         (!MUT_STALE_PAGE && inv_page_valid_i && (phys_page_i == inv_phys_page_i));
        inv_block_rf_c = inv_all_i || (!MUT_STALE_PAGE && inv_page_valid_i);

        for (int unsigned w = 0; w < WAYS; w = w + 1) begin
            cross_inv_v = !MUT_STALE_PAGE && inv_page_valid_i &&
                          ent_cross_page_q[w][lk_set_c] &&
                          (ent_phys_page_hi_q[w][lk_set_c] == inv_phys_page_i);
            if (valid_q[w][lk_set_c] &&
                !cross_inv_v &&
                (ent_va_pc_q[w][lk_set_c]     == va_pc_i) &&
                (ent_asid_q[w][lk_set_c]      == asid_i) &&
                (ent_pack_hash_q[w][lk_set_c] == pack_hash_i) &&
                (ent_epoch_q[w][lk_set_c]     == decode_epoch_i) &&
                (ent_mode_key_q[w][lk_set_c]  == mode_key_i) &&
                (ent_phys_page_q[w][lk_set_c] == phys_page_i) &&
                (ent_code_gen_q[w][lk_set_c]  == code_gen_i)) begin
                way_hit_c[w] = 1'b1;
            end
        end

        if (lookup_valid_i && perm_gate_c && !inv_block_lk_c && (way_hit_c != {WAYS{1'b0}})) begin
            hit_o     = 1'b1;
            hit_way_c = way_hit_c[1];
            template_id_o = ent_tpl_id_q[hit_way_c][lk_set_c];
            insn_len_o    = ent_insn_len_q[hit_way_c][lk_set_c];
            field0_o      = ent_field0_q[hit_way_c][lk_set_c];
            field1_o      = ent_field1_q[hit_way_c][lk_set_c];
            field2_o      = ent_field2_q[hit_way_c][lk_set_c];
            field3_o      = ent_field3_q[hit_way_c][lk_set_c];
            mpp_hint_valid_o     = ent_mpp_valid_q[hit_way_c][lk_set_c];
            mpp_hint_is_store_o  = ent_mpp_store_q[hit_way_c][lk_set_c];
            mpp_hint_size_o      = ent_mpp_size_q[hit_way_c][lk_set_c];
            mpp_hint_base_slot_o = ent_mpp_slot_q[hit_way_c][lk_set_c];
            mpp_hint_disp_o      = ent_mpp_disp_q[hit_way_c][lk_set_c];
        end

        // Refill target way selection (hit overwrite > invalid way > LRU)
        rf_match_c = {WAYS{1'b0}};
        for (int unsigned w = 0; w < WAYS; w = w + 1) begin
            if (valid_q[w][rf_set_c] &&
                (ent_va_pc_q[w][rf_set_c]     == refill_va_pc_i) &&
                (ent_asid_q[w][rf_set_c]      == refill_asid_i) &&
                (ent_pack_hash_q[w][rf_set_c] == refill_pack_hash_i) &&
                (ent_epoch_q[w][rf_set_c]     == refill_decode_epoch_i) &&
                (ent_mode_key_q[w][rf_set_c]  == refill_mode_key_i) &&
                (ent_phys_page_q[w][rf_set_c] == refill_phys_page_i) &&
                (ent_code_gen_q[w][rf_set_c]  == refill_code_gen_i)) begin
                rf_match_c[w] = 1'b1;
            end
        end

        if (rf_match_c[0]) begin
            rf_victim_way_c = 1'b0;
        end else if (rf_match_c[1]) begin
            rf_victim_way_c = 1'b1;
        end else if (!valid_q[0][rf_set_c]) begin
            rf_victim_way_c = 1'b0;
        end else if (!valid_q[1][rf_set_c]) begin
            rf_victim_way_c = 1'b1;
        end else begin
            rf_victim_way_c = lru_q[rf_set_c];
        end
    end

    always_ff @(posedge clk_i) begin : ff_cbc
        if (!rst_n_i) begin
            for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                valid_q[w] <= {SETS{1'b0}};
                for (int unsigned s = 0; s < SETS; s = s + 1) begin
                    ent_va_pc_q[w][s]        <= 64'd0;
                    ent_asid_q[w][s]         <= 16'd0;
                    ent_pack_hash_q[w][s]    <= 32'd0;
                    ent_epoch_q[w][s]        <= 8'd0;
                    ent_mode_key_q[w][s]     <= 8'd0;
                    ent_phys_page_q[w][s]    <= 44'd0;
                    ent_cross_page_q[w][s]   <= 1'b0;
                    ent_phys_page_hi_q[w][s] <= 44'd0;
                    ent_code_gen_q[w][s]     <= 16'd0;
                    ent_tpl_id_q[w][s]       <= 6'd0;
                    ent_insn_len_q[w][s]     <= 5'd0;
                    ent_field0_q[w][s]       <= 64'd0;
                    ent_field1_q[w][s]       <= 64'd0;
                    ent_field2_q[w][s]       <= 64'd0;
                    ent_field3_q[w][s]       <= 64'd0;
                    ent_mpp_valid_q[w][s]    <= 1'b0;
                    ent_mpp_store_q[w][s]    <= 1'b0;
                    ent_mpp_size_q[w][s]     <= 2'd0;
                    ent_mpp_slot_q[w][s]     <= 5'd0;
                    ent_mpp_disp_q[w][s]     <= 64'd0;
                end
            end
            lru_q       <= {SETS{1'b0}};
            inv_ack_q   <= 1'b0;
            hit_ctr_q   <= 32'd0;
            miss_ctr_q  <= 32'd0;
            inv_ctr_q   <= 32'd0;
            scrub_ctr_q <= 32'd0;
        end else begin
            logic scrub_inc_v;
            scrub_inc_v = 1'b0;
            inv_ack_q <= 1'b0;

            if (lookup_valid_i) begin
                if (hit_o) begin
                    hit_ctr_q       <= hit_ctr_q + 32'd1;
                    lru_q[lk_set_c] <= ~hit_way_c;
                end else if (!lookup_is_spec_i) begin
                    miss_ctr_q <= miss_ctr_q + 32'd1;
                end
            end

            // Refill (suppressed if any invalidation overlaps same cycle)
            if (refill_valid_i && !inv_block_rf_c &&
                (MUT_SKIP_PERM || refill_exec_perm_ok_i)) begin
                if (valid_q[rf_victim_way_c][rf_set_c] && !rf_match_c[rf_victim_way_c]) begin
                    scrub_inc_v = 1'b1;
                end
                valid_q[rf_victim_way_c][rf_set_c]            <= 1'b1;
                ent_va_pc_q[rf_victim_way_c][rf_set_c]        <= refill_va_pc_i;
                ent_asid_q[rf_victim_way_c][rf_set_c]         <= refill_asid_i;
                ent_pack_hash_q[rf_victim_way_c][rf_set_c]    <= refill_pack_hash_i;
                ent_epoch_q[rf_victim_way_c][rf_set_c]        <= refill_decode_epoch_i;
                ent_mode_key_q[rf_victim_way_c][rf_set_c]     <= refill_mode_key_i;
                ent_phys_page_q[rf_victim_way_c][rf_set_c]    <= refill_phys_page_i;
                ent_cross_page_q[rf_victim_way_c][rf_set_c]   <= refill_cross_page_i;
                ent_phys_page_hi_q[rf_victim_way_c][rf_set_c] <= refill_cross_page_i
                                                                 ? refill_phys_page_hi_i : 44'd0;
                ent_code_gen_q[rf_victim_way_c][rf_set_c]     <= refill_code_gen_i;
                ent_tpl_id_q[rf_victim_way_c][rf_set_c]       <= refill_template_id_i;
                ent_insn_len_q[rf_victim_way_c][rf_set_c]     <= refill_insn_len_i;
                ent_field0_q[rf_victim_way_c][rf_set_c]       <= refill_field0_i;
                ent_field1_q[rf_victim_way_c][rf_set_c]       <= refill_field1_i;
                ent_field2_q[rf_victim_way_c][rf_set_c]       <= refill_field2_i;
                ent_field3_q[rf_victim_way_c][rf_set_c]       <= refill_field3_i;
                ent_mpp_valid_q[rf_victim_way_c][rf_set_c]    <= refill_mpp_valid_i;
                ent_mpp_store_q[rf_victim_way_c][rf_set_c]    <= refill_mpp_is_store_i;
                ent_mpp_size_q[rf_victim_way_c][rf_set_c]     <= refill_mpp_size_i;
                ent_mpp_slot_q[rf_victim_way_c][rf_set_c]     <= refill_mpp_base_slot_i;
                ent_mpp_disp_q[rf_victim_way_c][rf_set_c]     <= refill_mpp_disp_i;
                lru_q[rf_set_c] <= ~rf_victim_way_c;
            end

            // Invalidation & zero-scrub precedence
            if (inv_all_i) begin
                for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                    valid_q[w] <= {SETS{1'b0}};
                    for (int unsigned s = 0; s < SETS; s = s + 1) begin
                        ent_va_pc_q[w][s]        <= 64'd0;
                        ent_asid_q[w][s]         <= 16'd0;
                        ent_pack_hash_q[w][s]    <= 32'd0;
                        ent_epoch_q[w][s]        <= 8'd0;
                        ent_mode_key_q[w][s]     <= 8'd0;
                        ent_phys_page_q[w][s]    <= 44'd0;
                        ent_cross_page_q[w][s]   <= 1'b0;
                        ent_phys_page_hi_q[w][s] <= 44'd0;
                        ent_code_gen_q[w][s]     <= 16'd0;
                        ent_tpl_id_q[w][s]       <= 6'd0;
                        ent_insn_len_q[w][s]     <= 5'd0;
                        ent_mpp_valid_q[w][s]    <= 1'b0;
                        ent_mpp_store_q[w][s]    <= 1'b0;
                        ent_mpp_size_q[w][s]     <= 2'd0;
                        ent_mpp_slot_q[w][s]     <= 5'd0;
                        ent_mpp_disp_q[w][s]     <= 64'd0;
                        if (!MUT_NO_SCRUB) begin
                            ent_field0_q[w][s] <= 64'd0;
                            ent_field1_q[w][s] <= 64'd0;
                            ent_field2_q[w][s] <= 64'd0;
                            ent_field3_q[w][s] <= 64'd0;
                        end
                    end
                end
                lru_q       <= {SETS{1'b0}};
                inv_ack_q   <= 1'b1;
                inv_ctr_q   <= inv_ctr_q + 32'd1;
                scrub_inc_v  = 1'b1;
            end else if (inv_page_valid_i) begin
                if (!MUT_STALE_PAGE) begin
                    for (int unsigned w = 0; w < WAYS; w = w + 1) begin
                        for (int unsigned s = 0; s < SETS; s = s + 1) begin
                            if (valid_q[w][s] &&
                                ((ent_phys_page_q[w][s] == inv_phys_page_i) ||
                                 (ent_cross_page_q[w][s] && (ent_phys_page_hi_q[w][s] == inv_phys_page_i)))) begin
                                valid_q[w][s]            <= 1'b0;
                                ent_va_pc_q[w][s]        <= 64'd0;
                                ent_asid_q[w][s]         <= 16'd0;
                                ent_pack_hash_q[w][s]    <= 32'd0;
                                ent_epoch_q[w][s]        <= 8'd0;
                                ent_mode_key_q[w][s]     <= 8'd0;
                                ent_phys_page_q[w][s]    <= 44'd0;
                                ent_cross_page_q[w][s]   <= 1'b0;
                                ent_phys_page_hi_q[w][s] <= 44'd0;
                                ent_code_gen_q[w][s]     <= 16'd0;
                                ent_tpl_id_q[w][s]       <= 6'd0;
                                ent_insn_len_q[w][s]     <= 5'd0;
                                ent_mpp_valid_q[w][s]    <= 1'b0;
                                ent_mpp_store_q[w][s]    <= 1'b0;
                                ent_mpp_size_q[w][s]     <= 2'd0;
                                ent_mpp_slot_q[w][s]     <= 5'd0;
                                ent_mpp_disp_q[w][s]     <= 64'd0;
                                if (!MUT_NO_SCRUB) begin
                                    ent_field0_q[w][s] <= 64'd0;
                                    ent_field1_q[w][s] <= 64'd0;
                                    ent_field2_q[w][s] <= 64'd0;
                                    ent_field3_q[w][s] <= 64'd0;
                                end
                                scrub_inc_v = 1'b1;
                            end
                        end
                    end
                end
                inv_ack_q <= 1'b1;
                inv_ctr_q <= inv_ctr_q + 32'd1;
            end

            if (scrub_inc_v && !MUT_NO_SCRUB) begin
                scrub_ctr_q <= scrub_ctr_q + 32'd1;
            end
        end
    end

    assign inv_ack_o     = inv_ack_q;
    assign o_hit_ctr_o   = hit_ctr_q;
    assign o_miss_ctr_o  = miss_ctr_q;
    assign o_inv_ctr_o   = inv_ctr_q;
    assign o_scrub_ctr_o = scrub_ctr_q;
    assign dbg_valid_o        = valid_q[dbg_way_i][dbg_set_i];
    assign dbg_field0_o       = ent_field0_q[dbg_way_i][dbg_set_i];
    assign hit_cross_page_o   = hit_o ? ent_cross_page_q[hit_way_c][lk_set_c] : 1'b0;
    assign hit_phys_page_hi_o = hit_o ? ent_phys_page_hi_q[hit_way_c][lk_set_c] : 44'd0;
    assign dbg_phys_page_o    = ent_phys_page_q[dbg_way_i][dbg_set_i];
    assign dbg_cross_page_o   = ent_cross_page_q[dbg_way_i][dbg_set_i];
    assign dbg_phys_page_hi_o = ent_phys_page_hi_q[dbg_way_i][dbg_set_i];

endmodule : mosaic_chimera_cbc

`default_nettype wire
