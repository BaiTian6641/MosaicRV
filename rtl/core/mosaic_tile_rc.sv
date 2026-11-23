// SPDX-License-Identifier: Apache-2.0
// MosaicRV — EF-04: Per-Site Write-Through Tile Register-Value Locality Cache.
//
// Keyed by `{hart_id, prf_tag, prf_gen, owner_gen}`, storing
// `{value[63:0], valid, durable_prf_acked, consumer_holds[3:0]}` across
// ENTRIES=16 fully-associative slots.
//
// Correctness & durability contract:
//   - `fill_valid_i` installs an entry with `durable_prf_acked <= 0` (backing PRF
//     write-through is still in flight; cache is never sole owner of an
//     uncommitted architectural value).
//   - `prf_wb_ack_valid_i` matching `{hart_id, prf_tag, prf_gen}` marks
//     `durable_prf_acked <= 1`.
//   - Replacement/eviction REFUSES to evict any valid entry with
//     `!durable_prf_acked || consumer_holds != 0`: `o_evict_refused_o` pulses
//     and `fill_fallback_prf_o` asserts so the fill drops cleanly to durable PRF
//     fallback.
//   - `rd_valid_i` hits ONLY when `{valid, hart_id, prf_tag, prf_gen, owner_gen}`
//     all match AND the entry is not invalidated in the same cycle.
//   - `o_drain_ready_o` is 1 ONLY when zero undurable entries and zero consumer
//     holds remain.

`default_nettype none
`resetall

module mosaic_tile_rc #(
    parameter int unsigned ENTRIES     = 16,
    parameter int unsigned HART_W      = 2,
    parameter int unsigned PRF_TAG_W   = 7,
    parameter int unsigned PRF_GEN_W   = 8,
    parameter int unsigned OWNER_GEN_W = 7,
    parameter int unsigned DATA_W      = 64,
    parameter int unsigned HOLD_W      = 4,
    localparam int unsigned IDX_W      = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES)
) (
    input  logic                   clk,
    input  logic                   rst_n,

    // Invalidation / lifecycle controls
    input  logic                   flush_i,
    input  logic                   owner_change_i,
    input  logic                   kill_valid_i,
    input  logic [HART_W-1:0]      kill_hart_i,
    input  logic [PRF_GEN_W-1:0]   kill_gen_i,
    input  logic                   recycle_valid_i,
    input  logic [HART_W-1:0]      recycle_hart_i,
    input  logic [PRF_TAG_W-1:0]   recycle_tag_i,

    // Fill port (write-through arrival before durable PRF ack)
    input  logic                   fill_valid_i,
    input  logic [HART_W-1:0]      fill_hart_i,
    input  logic [PRF_TAG_W-1:0]   fill_prf_tag_i,
    input  logic [PRF_GEN_W-1:0]   fill_prf_gen_i,
    input  logic [OWNER_GEN_W-1:0] fill_owner_gen_i,
    input  logic [DATA_W-1:0]      fill_data_i,
    output logic                   fill_ok_o,
    output logic                   fill_fallback_prf_o,

    // Durable backing PRF writeback acknowledgement
    input  logic                   prf_wb_ack_valid_i,
    input  logic [HART_W-1:0]      prf_wb_ack_hart_i,
    input  logic [PRF_TAG_W-1:0]   prf_wb_ack_tag_i,
    input  logic [PRF_GEN_W-1:0]   prf_wb_ack_gen_i,

    // Lookup port (combinational)
    input  logic                   rd_valid_i,
    input  logic [HART_W-1:0]      rd_hart_i,
    input  logic [PRF_TAG_W-1:0]   rd_prf_tag_i,
    input  logic [PRF_GEN_W-1:0]   rd_prf_gen_i,
    input  logic [OWNER_GEN_W-1:0] rd_owner_gen_i,
    output logic                   rd_hit_o,
    output logic                   rd_miss_o,
    output logic [DATA_W-1:0]      rd_data_o,
    output logic                   rd_durable_o,
    output logic [HOLD_W-1:0]      rd_holds_o,
    output logic [IDX_W-1:0]       rd_hit_idx_o,

    // Consumer hold acquire / release
    input  logic                   hold_acq_i,
    input  logic [HART_W-1:0]      hold_acq_hart_i,
    input  logic [PRF_TAG_W-1:0]   hold_acq_tag_i,
    input  logic [PRF_GEN_W-1:0]   hold_acq_gen_i,
    input  logic [OWNER_GEN_W-1:0] hold_acq_owner_gen_i,
    output logic                   hold_acq_ok_o,
    output logic                   hold_acq_full_o,

    input  logic                   hold_rel_i,
    input  logic [HART_W-1:0]      hold_rel_hart_i,
    input  logic [PRF_TAG_W-1:0]   hold_rel_tag_i,
    input  logic [PRF_GEN_W-1:0]   hold_rel_gen_i,
    input  logic [OWNER_GEN_W-1:0] hold_rel_owner_gen_i,

    // Debug / formal inspection port
    input  logic [IDX_W-1:0]       dbg_index_i,
    output logic                   dbg_valid_o,
    output logic [HART_W-1:0]      dbg_hart_o,
    output logic [PRF_TAG_W-1:0]   dbg_prf_tag_o,
    output logic [PRF_GEN_W-1:0]   dbg_prf_gen_o,
    output logic [OWNER_GEN_W-1:0] dbg_owner_gen_o,
    output logic [DATA_W-1:0]      dbg_data_o,
    output logic                   dbg_durable_o,
    output logic [HOLD_W-1:0]      dbg_holds_o,

    // Status pulses & telemetry counters
    output logic                   o_evict_valid_o,
    output logic                   o_evict_refused_o,
    output logic                   o_drain_ready_o,
    output logic [IDX_W:0]         o_valid_count_o,
    output logic [31:0]            o_hit_ctr_o,
    output logic [31:0]            o_miss_ctr_o,
    output logic [31:0]            o_fill_ctr_o,
    output logic [31:0]            o_evict_ctr_o,
    output logic [31:0]            o_evict_refused_ctr_o,
    output logic [31:0]            o_inv_ctr_o
);

    localparam logic [HOLD_W-1:0] HOLD_ZERO = {HOLD_W{1'b0}};
    localparam logic [HOLD_W-1:0] HOLD_ONE  = {{(HOLD_W-1){1'b0}}, 1'b1};
    localparam logic [HOLD_W-1:0] HOLD_MAX  = {HOLD_W{1'b1}};
    localparam logic [IDX_W-1:0]  IDX_ONE   = {{(IDX_W-1){1'b0}}, 1'b1};

    // --------------------------------------------------------- cache entries
    logic [ENTRIES-1:0]     ent_valid_q;
    logic [HART_W-1:0]      ent_hart_q      [0:ENTRIES-1];
    logic [PRF_TAG_W-1:0]   ent_prf_tag_q   [0:ENTRIES-1];
    logic [PRF_GEN_W-1:0]   ent_prf_gen_q   [0:ENTRIES-1];
    logic [OWNER_GEN_W-1:0] ent_owner_gen_q [0:ENTRIES-1];
    logic [DATA_W-1:0]      ent_value_q     [0:ENTRIES-1];
    logic [ENTRIES-1:0]     ent_durable_q;
    logic [HOLD_W-1:0]      ent_holds_q     [0:ENTRIES-1];

    logic [IDX_W-1:0]       rr_q;
    logic                   evict_valid_q;
    logic                   evict_refused_q;

    logic [31:0]            hit_ctr_q;
    logic [31:0]            miss_ctr_q;
    logic [31:0]            fill_ctr_q;
    logic [31:0]            evict_ctr_q;
    logic [31:0]            evict_refused_ctr_q;
    logic [31:0]            inv_ctr_q;

    // --------------------------------------------------- combinational signals
    logic                   kill_all_c;
    logic [ENTRIES-1:0]     kill_entry_c;
    logic                   fill_self_killed_c;

    logic [ENTRIES-1:0]     rd_match_c;
    logic                   rd_hit_c;
    logic [DATA_W-1:0]      rd_data_c;
    logic                   rd_durable_c;
    logic [HOLD_W-1:0]      rd_holds_c;
    logic [IDX_W-1:0]       rd_hit_idx_c;

    logic [ENTRIES-1:0]     fill_same_key_c;
    logic                   fill_same_found_c;
    logic [IDX_W-1:0]       fill_same_idx_c;
    logic                   fill_free_found_c;
    logic [IDX_W-1:0]       fill_free_idx_c;
    logic                   fill_victim_found_c;
    logic [IDX_W-1:0]       fill_victim_idx_c;
    logic                   fill_accept_c;
    logic                   fill_refused_c;
    logic                   fill_did_evict_c;
    logic [IDX_W-1:0]       fill_target_idx_c;

    logic [ENTRIES-1:0]     acq_match_c;
    logic [ENTRIES-1:0]     rel_match_c;
    logic                   acq_ok_c;
    logic                   acq_full_c;

    logic [ENTRIES-1:0]     ack_match_c;
    logic                   drain_ready_c;
    logic [IDX_W:0]         valid_count_c;

    // --------------------------------------------------- invalidations & match
    always_comb begin : inv_and_match
        kill_all_c         = flush_i || owner_change_i;
        kill_entry_c       = {ENTRIES{1'b0}};
        rd_match_c         = {ENTRIES{1'b0}};
        rd_hit_c           = 1'b0;
        rd_data_c          = {DATA_W{1'b0}};
        rd_durable_c       = 1'b0;
        rd_holds_c         = HOLD_ZERO;
        rd_hit_idx_c       = {IDX_W{1'b0}};

        acq_match_c        = {ENTRIES{1'b0}};
        rel_match_c        = {ENTRIES{1'b0}};
        acq_ok_c           = 1'b0;
        acq_full_c         = 1'b0;
        ack_match_c        = {ENTRIES{1'b0}};

        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            logic k_hit;
            k_hit = kill_all_c ||
                    (kill_valid_i && ent_valid_q[i] &&
                     (ent_hart_q[i] == kill_hart_i) && (ent_prf_gen_q[i] == kill_gen_i)) ||
                    (recycle_valid_i && ent_valid_q[i] &&
                     (ent_hart_q[i] == recycle_hart_i) && (ent_prf_tag_q[i] == recycle_tag_i));
            kill_entry_c[i] = k_hit;

            if (ent_valid_q[i] && !k_hit) begin
`ifdef MOSAIC_RC_MUTANT_IGNORE_GEN
                // Mutant: drops prf_gen and owner_gen from lookup match
                rd_match_c[i] = (ent_hart_q[i] == rd_hart_i) &&
                                (ent_prf_tag_q[i] == rd_prf_tag_i);
`else
                rd_match_c[i] = (ent_hart_q[i] == rd_hart_i) &&
                                (ent_prf_tag_q[i] == rd_prf_tag_i) &&
                                (ent_prf_gen_q[i] == rd_prf_gen_i) &&
                                (ent_owner_gen_q[i] == rd_owner_gen_i);
`endif

                acq_match_c[i] = (ent_hart_q[i] == hold_acq_hart_i) &&
                                 (ent_prf_tag_q[i] == hold_acq_tag_i) &&
                                 (ent_prf_gen_q[i] == hold_acq_gen_i) &&
                                 (ent_owner_gen_q[i] == hold_acq_owner_gen_i);

                rel_match_c[i] = (ent_hart_q[i] == hold_rel_hart_i) &&
                                 (ent_prf_tag_q[i] == hold_rel_tag_i) &&
                                 (ent_prf_gen_q[i] == hold_rel_gen_i) &&
                                 (ent_owner_gen_q[i] == hold_rel_owner_gen_i);

                ack_match_c[i] = prf_wb_ack_valid_i &&
                                 (ent_hart_q[i] == prf_wb_ack_hart_i) &&
                                 (ent_prf_tag_q[i] == prf_wb_ack_tag_i) &&
                                 (ent_prf_gen_q[i] == prf_wb_ack_gen_i);
            end
        end

        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            if (rd_valid_i && rd_match_c[i] && !rd_hit_c) begin
                rd_hit_c     = 1'b1;
                rd_data_c    = ent_value_q[i];
                rd_durable_c = ent_durable_q[i];
                rd_holds_c   = ent_holds_q[i];
                rd_hit_idx_c = IDX_W'(i);
            end
        end

        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            logic rel_same;
            rel_same = hold_rel_i && rel_match_c[i];
            if (hold_acq_i && acq_match_c[i]) begin
                if ((ent_holds_q[i] != HOLD_MAX) || rel_same) begin
                    acq_ok_c = 1'b1;
                end else begin
                    acq_full_c = 1'b1;
                end
            end
        end
    end

    always_comb begin : fill_match_comb
        fill_self_killed_c = 1'b0;
        fill_same_key_c    = {ENTRIES{1'b0}};
        if (kill_all_c ||
            (kill_valid_i && (kill_hart_i == fill_hart_i) && (kill_gen_i == fill_prf_gen_i)) ||
            (recycle_valid_i && (recycle_hart_i == fill_hart_i) && (recycle_tag_i == fill_prf_tag_i))) begin
            fill_self_killed_c = 1'b1;
        end
        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            if (ent_valid_q[i] && !kill_entry_c[i]) begin
                fill_same_key_c[i] = (ent_hart_q[i] == fill_hart_i) &&
                                     (ent_prf_tag_q[i] == fill_prf_tag_i) &&
                                     (ent_prf_gen_q[i] == fill_prf_gen_i) &&
                                     (ent_owner_gen_q[i] == fill_owner_gen_i);
            end
        end
    end

    // --------------------------------------------------- fill & eviction policy
    always_comb begin : fill_and_evict
        fill_same_found_c   = 1'b0;
        fill_same_idx_c     = {IDX_W{1'b0}};
        fill_free_found_c   = 1'b0;
        fill_free_idx_c     = {IDX_W{1'b0}};
        fill_victim_found_c = 1'b0;
        fill_victim_idx_c   = rr_q;
        fill_accept_c       = 1'b0;
        fill_refused_c      = 1'b0;
        fill_did_evict_c    = 1'b0;
        fill_target_idx_c   = {IDX_W{1'b0}};

        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            if (fill_same_key_c[i] && !fill_same_found_c) begin
                fill_same_found_c = 1'b1;
                fill_same_idx_c   = IDX_W'(i);
            end
            if (!ent_valid_q[i] && !fill_free_found_c) begin
                fill_free_found_c = 1'b1;
                fill_free_idx_c   = IDX_W'(i);
            end
        end

        for (int unsigned k = 0; k < ENTRIES; k = k + 1) begin
            logic [IDX_W-1:0] cand_idx;
            logic             evictable;
            cand_idx = rr_q + IDX_W'(k);
`ifdef MOSAIC_RC_MUTANT_DROP_UNDURABLE
            // Mutant: allows evicting an entry with !durable_prf_acked
            evictable = ent_valid_q[cand_idx] && (ent_holds_q[cand_idx] == HOLD_ZERO);
`else
            evictable = ent_valid_q[cand_idx] &&
                        ent_durable_q[cand_idx] &&
                        (ent_holds_q[cand_idx] == HOLD_ZERO);
`endif
            if (evictable && !fill_victim_found_c) begin
                fill_victim_found_c = 1'b1;
                fill_victim_idx_c   = cand_idx;
            end
        end

        if (fill_valid_i && !fill_self_killed_c) begin
            if (fill_same_found_c) begin
                if (ent_holds_q[fill_same_idx_c] == HOLD_ZERO) begin
                    fill_accept_c     = 1'b1;
                    fill_target_idx_c = fill_same_idx_c;
                end else begin
                    fill_refused_c    = 1'b1;
                end
            end else if (fill_free_found_c) begin
                fill_accept_c     = 1'b1;
                fill_target_idx_c = fill_free_idx_c;
            end else if (fill_victim_found_c) begin
                fill_accept_c     = 1'b1;
                fill_did_evict_c  = 1'b1;
                fill_target_idx_c = fill_victim_idx_c;
            end else begin
                fill_refused_c    = 1'b1;
            end
        end else if (fill_valid_i && fill_self_killed_c) begin
            fill_refused_c = 1'b1;
        end
    end

    // --------------------------------------------------- drain & valid count
    always_comb begin : status_eval
        logic any_undurable;
        logic any_held;
        any_undurable = 1'b0;
        any_held      = 1'b0;
        valid_count_c = {(IDX_W+1){1'b0}};
        for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
            if (ent_valid_q[i]) begin
                valid_count_c = valid_count_c + {{IDX_W{1'b0}}, 1'b1};
                if (!ent_durable_q[i]) begin
                    any_undurable = 1'b1;
                end
                if (ent_holds_q[i] != HOLD_ZERO) begin
                    any_held = 1'b1;
                end
            end
        end
        drain_ready_c = !any_undurable && !any_held;
    end

    // -------------------------------------------------------- outputs
    assign rd_hit_o              = rd_hit_c;
    assign rd_miss_o             = rd_valid_i && !rd_hit_c;
    assign rd_data_o             = rd_data_c;
    assign rd_durable_o          = rd_durable_c;
    assign rd_holds_o            = rd_holds_c;
    assign rd_hit_idx_o          = rd_hit_idx_c;

    assign fill_ok_o             = fill_accept_c;
    assign fill_fallback_prf_o   = fill_refused_c;

    assign hold_acq_ok_o         = acq_ok_c;
    assign hold_acq_full_o       = acq_full_c;

    assign dbg_valid_o           = ent_valid_q[dbg_index_i];
    assign dbg_hart_o            = ent_hart_q[dbg_index_i];
    assign dbg_prf_tag_o         = ent_prf_tag_q[dbg_index_i];
    assign dbg_prf_gen_o         = ent_prf_gen_q[dbg_index_i];
    assign dbg_owner_gen_o       = ent_owner_gen_q[dbg_index_i];
    assign dbg_data_o            = ent_value_q[dbg_index_i];
    assign dbg_durable_o         = ent_durable_q[dbg_index_i];
    assign dbg_holds_o           = ent_holds_q[dbg_index_i];

    assign o_evict_valid_o       = evict_valid_q;
    assign o_evict_refused_o     = evict_refused_q;
    assign o_drain_ready_o       = drain_ready_c;
    assign o_valid_count_o       = valid_count_c;
    assign o_hit_ctr_o           = hit_ctr_q;
    assign o_miss_ctr_o          = miss_ctr_q;
    assign o_fill_ctr_o          = fill_ctr_q;
    assign o_evict_ctr_o         = evict_ctr_q;
    assign o_evict_refused_ctr_o = evict_refused_ctr_q;
    assign o_inv_ctr_o           = inv_ctr_q;

    // --------------------------------------------------- sequential updates
    always_ff @(posedge clk) begin : state_update
        if (!rst_n) begin
            ent_valid_q         <= {ENTRIES{1'b0}};
            ent_durable_q       <= {ENTRIES{1'b0}};
            rr_q                <= {IDX_W{1'b0}};
            evict_valid_q       <= 1'b0;
            evict_refused_q     <= 1'b0;
            hit_ctr_q           <= 32'd0;
            miss_ctr_q          <= 32'd0;
            fill_ctr_q          <= 32'd0;
            evict_ctr_q         <= 32'd0;
            evict_refused_ctr_q <= 32'd0;
            inv_ctr_q           <= 32'd0;

            for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
                ent_hart_q[i]      <= {HART_W{1'b0}};
                ent_prf_tag_q[i]   <= {PRF_TAG_W{1'b0}};
                ent_prf_gen_q[i]   <= {PRF_GEN_W{1'b0}};
                ent_owner_gen_q[i] <= {OWNER_GEN_W{1'b0}};
                ent_value_q[i]     <= {DATA_W{1'b0}};
                ent_holds_q[i]     <= HOLD_ZERO;
            end
        end else begin
            evict_valid_q   <= fill_did_evict_c;
            evict_refused_q <= fill_refused_c;

            for (int unsigned i = 0; i < ENTRIES; i = i + 1) begin
                if (kill_entry_c[i]) begin
                    ent_valid_q[i]   <= 1'b0;
                    ent_durable_q[i] <= 1'b0;
                    ent_holds_q[i]   <= HOLD_ZERO;
                end else begin
                    if (ack_match_c[i]) begin
                        ent_durable_q[i] <= 1'b1;
                    end

                    if (ent_valid_q[i]) begin
                        logic do_acq_i;
                        logic do_rel_i;
                        do_acq_i = hold_acq_i && acq_match_c[i];
                        do_rel_i = hold_rel_i && rel_match_c[i];
                        if (do_acq_i && !do_rel_i) begin
                            if (ent_holds_q[i] != HOLD_MAX) begin
                                ent_holds_q[i] <= ent_holds_q[i] + HOLD_ONE;
                            end
                        end else if (!do_acq_i && do_rel_i) begin
                            if (ent_holds_q[i] != HOLD_ZERO) begin
                                ent_holds_q[i] <= ent_holds_q[i] - HOLD_ONE;
                            end
                        end
                    end
                end
            end

            if (fill_accept_c) begin
                ent_valid_q[fill_target_idx_c]     <= 1'b1;
                ent_hart_q[fill_target_idx_c]      <= fill_hart_i;
                ent_prf_tag_q[fill_target_idx_c]   <= fill_prf_tag_i;
                ent_prf_gen_q[fill_target_idx_c]   <= fill_prf_gen_i;
                ent_owner_gen_q[fill_target_idx_c] <= fill_owner_gen_i;
                ent_value_q[fill_target_idx_c]     <= fill_data_i;
                ent_durable_q[fill_target_idx_c]   <= 1'b0;
                if (!fill_same_found_c) begin
                    ent_holds_q[fill_target_idx_c] <= HOLD_ZERO;
                end
                if (fill_did_evict_c) begin
                    rr_q <= fill_target_idx_c + IDX_ONE;
                end
            end

            if (rd_valid_i) begin
                if (rd_hit_c) begin
                    hit_ctr_q <= hit_ctr_q + 32'd1;
                end else begin
                    miss_ctr_q <= miss_ctr_q + 32'd1;
                end
            end

            if (fill_accept_c) begin
                fill_ctr_q <= fill_ctr_q + 32'd1;
            end
            if (fill_did_evict_c) begin
                evict_ctr_q <= evict_ctr_q + 32'd1;
            end
            if (fill_refused_c) begin
                evict_refused_ctr_q <= evict_refused_ctr_q + 32'd1;
            end
            if (|kill_entry_c) begin
                inv_ctr_q <= inv_ctr_q + 32'd1;
            end
        end
    end

endmodule : mosaic_tile_rc

`resetall
`default_nettype wire
