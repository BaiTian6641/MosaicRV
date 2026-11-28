// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-03: Occurrence-bound MemoryPreviewToken Table & LSQ Validation.
//
// Properties enforced:
//   * 16-slot occurrence-bound token table with FSM:
//       FREE -> GATED -> IN_FLIGHT -> READY <-> ATTACHED -> VALIDATED -> CONSUMED -> FREE
//       plus CANCEL_DRAIN (quarantines slots with in-flight memory responses
//       until response arrives, preventing ABA slot/generation aliasing).
//   * Real-AGU/LSQ validation requires ALL of:
//       tok_live && (tok_gen == req_tok_gen) && (occ_id == req_occ_id) &&
//       (occ_gen == req_occ_gen) && (actual_pa == pred_pa) &&
//       (actual_size == size) && (asid_gen == cur_asid_gen) &&
//       (perm_gen == cur_perm_gen) && (line_ver == cur_line_ver) &&
//       !sq_older_overlap_i && !sq_unresolved_older_i.
//     Any failure asserts val_fallback_o = 1 and drops the token safely.
//   * Token conservation: created_ctr_o == live_ctr_o + consumed_ctr_o + dropped_ctr_o.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_TOK_MUTANT_TAG_ONLY
//   - MOSAIC_TOK_MUTANT_SKIP_SQ_CHECK

`default_nettype none

module mosaic_preview_token (
    input  logic        clk_i,
    input  logic        rst_i,

    // Token creation (from MPP gate)
    input  logic        create_valid_i,
    input  logic [15:0] create_occ_id_i,
    input  logic [7:0]  create_occ_gen_i,
    input  logic [63:0] create_pred_va_i,
    input  logic [63:0] create_pred_pa_i,
    input  logic [1:0]  create_size_i,
    input  logic [15:0] create_asid_gen_i,
    input  logic [15:0] create_perm_gen_i,
    input  logic [15:0] create_line_ver_i,
    output logic        create_ack_o,
    output logic [3:0]  create_slot_o,
    output logic [7:0]  create_tok_gen_o,

    // Transition GATED -> IN_FLIGHT when IMC launches bus transaction
    input  logic        issue_valid_i,
    input  logic [3:0]  issue_slot_i,
    input  logic [7:0]  issue_tok_gen_i,

    // Memory/IMC response arrival (may arrive before or after ATTACH)
    input  logic        resp_valid_i,
    input  logic [3:0]  resp_slot_i,
    input  logic [7:0]  resp_tok_gen_i,
    input  logic [63:0] resp_data_i,
    input  logic [15:0] resp_line_ver_i,
    input  logic        resp_fault_i,

    // Rename/LSQ occurrence attach (may interleave before or after READY)
    input  logic        attach_valid_i,
    input  logic [3:0]  attach_slot_i,
    input  logic [7:0]  attach_tok_gen_i,
    input  logic [15:0] attach_occ_id_i,
    input  logic [7:0]  attach_occ_gen_i,
    input  logic [5:0]  attach_rob_idx_i,
    input  logic [3:0]  attach_attempt_gen_i,
    output logic        attach_ack_o,

    // Real-AGU / LSQ validation
    input  logic        val_valid_i,
    input  logic [3:0]  val_slot_i,
    input  logic [7:0]  val_tok_gen_i,
    input  logic [15:0] val_occ_id_i,
    input  logic [7:0]  val_occ_gen_i,
    input  logic [5:0]  val_rob_idx_i,
    input  logic [3:0]  val_attempt_gen_i,
    input  logic [63:0] val_actual_pa_i,
    input  logic [1:0]  val_actual_size_i,
    input  logic [15:0] cur_asid_gen_i,
    input  logic [15:0] cur_perm_gen_i,
    input  logic [15:0] cur_line_ver_i,
    input  logic        sq_older_overlap_i,
    input  logic        sq_unresolved_older_i,
    output logic        val_pass_o,
    output logic        val_fallback_o,
    output logic [63:0] val_data_o,

    // Retire/consume validated token
    input  logic        consume_valid_i,
    input  logic [3:0]  consume_slot_i,
    input  logic [7:0]  consume_tok_gen_i,

    // Cancellation (by slot+gen, by occurrence, or full flush)
    input  logic        cancel_valid_i,
    input  logic        cancel_all_i,
    input  logic        cancel_by_occ_i,
    input  logic [3:0]  cancel_slot_i,
    input  logic [7:0]  cancel_tok_gen_i,
    input  logic [15:0] cancel_occ_id_i,
    input  logic [7:0]  cancel_occ_gen_i,

    // Optional per-line store/snoop invalidation (Wave 10D-4, default-off)
    input  logic        snoop_wr_valid_i   = 1'b0,
    input  logic [57:0] snoop_wr_pa_line_i = 58'd0,
    input  logic        snoop_wr_all_i     = 1'b0,

    // Debug & Conservation outputs
    input  logic [3:0]  dbg_slot_i,
    output logic [2:0]  dbg_state_o,
    output logic [7:0]  dbg_tok_gen_o,
    output logic        dbg_inflight_o,
    output logic        dbg_data_ready_o,
    output logic        dbg_attached_o,
    output logic [63:0] dbg_pred_va_o,
    output logic [31:0] created_ctr_o,
    output logic [31:0] live_ctr_o,
    output logic [31:0] consumed_ctr_o,
    output logic [31:0] dropped_ctr_o,
    output logic [31:0] draining_ctr_o,
    output logic        conservation_ok_o
);

    localparam int unsigned SLOTS = 16;

    localparam logic [2:0] ST_FREE         = 3'd0;
    localparam logic [2:0] ST_GATED        = 3'd1;
    localparam logic [2:0] ST_IN_FLIGHT    = 3'd2;
    localparam logic [2:0] ST_READY        = 3'd3;
    localparam logic [2:0] ST_ATTACHED     = 3'd4;
    localparam logic [2:0] ST_VALIDATED    = 3'd5;
    localparam logic [2:0] ST_CONSUMED     = 3'd6;
    localparam logic [2:0] ST_CANCEL_DRAIN = 3'd7;

`ifdef MOSAIC_TOK_MUTANT_TAG_ONLY
    localparam logic MUT_TAG_ONLY = 1'b1;
`else
    localparam logic MUT_TAG_ONLY = 1'b0;
`endif

`ifdef MOSAIC_TOK_MUTANT_SKIP_SQ_CHECK
    localparam logic MUT_SKIP_SQ = 1'b1;
`else
    localparam logic MUT_SKIP_SQ = 1'b0;
`endif

`ifdef MOSAIC_QMAP_MUTANT_SKIP_LINE_SNOOP
    localparam logic MUT_SKIP_LINE_SNOOP = 1'b1;
`else
    localparam logic MUT_SKIP_LINE_SNOOP = 1'b0;
`endif

    // Per-slot token storage
    logic [2:0]  st_q          [0:SLOTS-1];
    logic [7:0]  tok_gen_q     [0:SLOTS-1];
    logic [15:0] occ_id_q      [0:SLOTS-1];
    logic [7:0]  occ_gen_q     [0:SLOTS-1];
    logic [63:0] pred_va_q     [0:SLOTS-1];
    logic [63:0] pred_pa_q     [0:SLOTS-1];
    logic [1:0]  size_q        [0:SLOTS-1];
    logic [15:0] asid_gen_q    [0:SLOTS-1];
    logic [15:0] perm_gen_q    [0:SLOTS-1];
    logic [15:0] line_ver_q    [0:SLOTS-1];
    logic [5:0]  rob_idx_q     [0:SLOTS-1];
    logic [3:0]  attempt_gen_q [0:SLOTS-1];
    logic [63:0] data_q        [0:SLOTS-1];
    logic        inflight_q    [0:SLOTS-1];
    logic        data_ready_q  [0:SLOTS-1];
    logic        attached_q    [0:SLOTS-1];
    logic        line_dirty_q  [0:SLOTS-1];

    logic [31:0] created_ctr_q;
    logic [31:0] consumed_ctr_q;
    logic [31:0] dropped_ctr_q;

    // Free slot search
    logic       free_found_c;
    logic [3:0] free_slot_c;
    logic [7:0] next_gen_c;

    always_comb begin : alloc_comb
        free_found_c = 1'b0;
        free_slot_c  = 4'd0;
        for (int unsigned s = 0; s < SLOTS; s++) begin
            if (!free_found_c && (st_q[s] == ST_FREE)) begin
                free_found_c = 1'b1;
                free_slot_c  = s[3:0];
            end
        end
        next_gen_c = tok_gen_q[free_slot_c] + 8'd1;
    end

    assign create_ack_o     = create_valid_i && free_found_c;
    assign create_slot_o    = free_slot_c;
    assign create_tok_gen_o = next_gen_c;

    // Helper predicates for live & cancel
    logic [SLOTS-1:0] slot_live_c;
    logic [SLOTS-1:0] slot_cancel_c;

    always_comb begin : cancel_eval_comb
        slot_live_c   = {SLOTS{1'b0}};
        slot_cancel_c = {SLOTS{1'b0}};
        for (int unsigned s = 0; s < SLOTS; s++) begin
            slot_live_c[s] = (st_q[s] == ST_GATED)    || (st_q[s] == ST_IN_FLIGHT) ||
                             (st_q[s] == ST_READY)    || (st_q[s] == ST_ATTACHED)  ||
                             (st_q[s] == ST_VALIDATED);
            if (cancel_valid_i && slot_live_c[s]) begin
                if (cancel_all_i) begin
                    slot_cancel_c[s] = 1'b1;
                end else if (cancel_by_occ_i) begin
                    slot_cancel_c[s] = (occ_id_q[s] == cancel_occ_id_i) &&
                                       (MUT_TAG_ONLY || (occ_gen_q[s] == cancel_occ_gen_i));
                end else begin
                    slot_cancel_c[s] = (s[3:0] == cancel_slot_i) &&
                                       (MUT_TAG_ONLY || (tok_gen_q[s] == cancel_tok_gen_i));
                end
            end
        end
    end

    // Attach evaluation
    logic attach_ok_c;
    always_comb begin : attach_eval_comb
        attach_ok_c = 1'b0;
        if (attach_valid_i && !slot_cancel_c[attach_slot_i]) begin
            if ((st_q[attach_slot_i] == ST_IN_FLIGHT) || (st_q[attach_slot_i] == ST_READY)) begin
                if ((occ_id_q[attach_slot_i] == attach_occ_id_i) &&
                    (MUT_TAG_ONLY || ((tok_gen_q[attach_slot_i] == attach_tok_gen_i) &&
                                      (occ_gen_q[attach_slot_i] == attach_occ_gen_i)))) begin
                    attach_ok_c = 1'b1;
                end
            end
        end
    end
    assign attach_ack_o = attach_ok_c;

    // Validation evaluation
    logic val_gen_ok_c;
    logic val_sq_ok_c;
    logic val_line_clean_c;
    logic val_state_ok_c;
    logic val_fields_ok_c;
    logic val_pass_c;
    logic val_drop_live_c;

    always_comb begin : val_eval_comb
        val_state_ok_c = slot_live_c[val_slot_i] && !slot_cancel_c[val_slot_i] &&
                         ((st_q[val_slot_i] == ST_READY) || (st_q[val_slot_i] == ST_ATTACHED)) &&
                         data_ready_q[val_slot_i] && attached_q[val_slot_i] && !inflight_q[val_slot_i];

        if (MUT_TAG_ONLY) begin
            val_gen_ok_c = 1'b1;
        end else begin
            val_gen_ok_c = (tok_gen_q[val_slot_i]     == val_tok_gen_i) &&
                           (occ_gen_q[val_slot_i]     == val_occ_gen_i) &&
                           (attempt_gen_q[val_slot_i] == val_attempt_gen_i);
        end

        if (MUT_SKIP_SQ) begin
            val_sq_ok_c = 1'b1;
        end else begin
            val_sq_ok_c = !sq_older_overlap_i && !sq_unresolved_older_i;
        end

        if (MUT_SKIP_LINE_SNOOP) begin
            val_line_clean_c = 1'b1;
        end else begin
            val_line_clean_c = !line_dirty_q[val_slot_i] &&
                               !(snoop_wr_valid_i &&
                                 (snoop_wr_all_i || (pred_pa_q[val_slot_i][63:6] == snoop_wr_pa_line_i)));
        end

        val_fields_ok_c = (occ_id_q[val_slot_i]   == val_occ_id_i) &&
                          (rob_idx_q[val_slot_i]  == val_rob_idx_i) &&
                          (pred_pa_q[val_slot_i]  == val_actual_pa_i) &&
                          (size_q[val_slot_i]     == val_actual_size_i) &&
                          (asid_gen_q[val_slot_i] == cur_asid_gen_i) &&
                          (perm_gen_q[val_slot_i] == cur_perm_gen_i) &&
                          (line_ver_q[val_slot_i] == cur_line_ver_i) &&
                          val_line_clean_c;

        val_pass_c = val_valid_i && val_state_ok_c && val_gen_ok_c && val_fields_ok_c && val_sq_ok_c;

        // If validation explicitly failed on a live token owned by this (slot, tok_gen), retire it
        val_drop_live_c = val_valid_i && !val_pass_c && slot_live_c[val_slot_i] && !slot_cancel_c[val_slot_i] &&
                          (tok_gen_q[val_slot_i] == val_tok_gen_i) &&
                          (occ_id_q[val_slot_i] == val_occ_id_i);
    end

    assign val_pass_o     = val_pass_c;
    assign val_fallback_o = val_valid_i && !val_pass_c;
    assign val_data_o     = val_pass_c ? data_q[val_slot_i] : 64'd0;

    // Live / draining popcount
    logic [31:0] live_cnt_c;
    logic [31:0] drain_cnt_c;

    always_comb begin : count_comb
        live_cnt_c  = 32'd0;
        drain_cnt_c = 32'd0;
        for (int unsigned s = 0; s < SLOTS; s++) begin
            if (slot_live_c[s]) begin
                live_cnt_c = live_cnt_c + 32'd1;
            end
            if (st_q[s] == ST_CANCEL_DRAIN) begin
                drain_cnt_c = drain_cnt_c + 32'd1;
            end
        end
    end

    always_ff @(posedge clk_i) begin : seq_state
        if (rst_i) begin
            created_ctr_q  <= 32'd0;
            consumed_ctr_q <= 32'd0;
            dropped_ctr_q  <= 32'd0;
            for (int unsigned s = 0; s < SLOTS; s++) begin
                st_q[s]          <= ST_FREE;
                tok_gen_q[s]     <= 8'd0;
                occ_id_q[s]      <= 16'd0;
                occ_gen_q[s]     <= 8'd0;
                pred_va_q[s]     <= 64'd0;
                pred_pa_q[s]     <= 64'd0;
                size_q[s]        <= 2'd0;
                asid_gen_q[s]    <= 16'd0;
                perm_gen_q[s]    <= 16'd0;
                line_ver_q[s]    <= 16'd0;
                rob_idx_q[s]     <= 6'd0;
                attempt_gen_q[s] <= 4'd0;
                data_q[s]        <= 64'd0;
                inflight_q[s]    <= 1'b0;
                data_ready_q[s]  <= 1'b0;
                attached_q[s]    <= 1'b0;
                line_dirty_q[s]  <= 1'b0;
            end
        end else begin
            logic [31:0] drop_delta;
            logic [31:0] cons_delta;
            drop_delta = 32'd0;
            cons_delta = 32'd0;

            for (int unsigned s = 0; s < SLOTS; s++) begin
                logic is_val_slot;
                logic is_issue_slot;
                logic is_resp_slot;
                logic is_attach_slot;
                logic is_consume_slot;

                is_val_slot     = (s[3:0] == val_slot_i);
                is_issue_slot   = issue_valid_i && (s[3:0] == issue_slot_i) &&
                                  (tok_gen_q[s] == issue_tok_gen_i);
                is_resp_slot    = resp_valid_i && (s[3:0] == resp_slot_i) &&
                                  (tok_gen_q[s] == resp_tok_gen_i);
                is_attach_slot  = attach_ok_c && (s[3:0] == attach_slot_i);
                is_consume_slot = consume_valid_i && (s[3:0] == consume_slot_i) &&
                                  (tok_gen_q[s] == consume_tok_gen_i);

                if (st_q[s] == ST_FREE) begin
                    if (create_ack_o && (s[3:0] == free_slot_c)) begin
                        st_q[s]          <= ST_GATED;
                        tok_gen_q[s]     <= next_gen_c;
                        occ_id_q[s]      <= create_occ_id_i;
                        occ_gen_q[s]     <= create_occ_gen_i;
                        pred_va_q[s]     <= create_pred_va_i;
                        pred_pa_q[s]     <= create_pred_pa_i;
                        size_q[s]        <= create_size_i;
                        asid_gen_q[s]    <= create_asid_gen_i;
                        perm_gen_q[s]    <= create_perm_gen_i;
                        line_ver_q[s]    <= create_line_ver_i;
                        rob_idx_q[s]     <= 6'd0;
                        attempt_gen_q[s] <= 4'd0;
                        data_q[s]        <= 64'd0;
                        inflight_q[s]    <= 1'b0;
                        data_ready_q[s]  <= 1'b0;
                        attached_q[s]    <= 1'b0;
                        line_dirty_q[s]  <= !MUT_SKIP_LINE_SNOOP && snoop_wr_valid_i &&
                                            (snoop_wr_all_i || (create_pred_pa_i[63:6] == snoop_wr_pa_line_i));
                    end
                end else if (st_q[s] == ST_CONSUMED) begin
                    st_q[s]         <= ST_FREE;
                    inflight_q[s]   <= 1'b0;
                    data_ready_q[s] <= 1'b0;
                    attached_q[s]   <= 1'b0;
                end else if (st_q[s] == ST_CANCEL_DRAIN) begin
                    if (is_resp_slot) begin
                        st_q[s]         <= ST_FREE;
                        inflight_q[s]   <= 1'b0;
                        data_ready_q[s] <= 1'b0;
                        attached_q[s]   <= 1'b0;
                    end
                end else begin
                    // Live states: GATED, IN_FLIGHT, READY, ATTACHED, VALIDATED
                    if (!MUT_SKIP_LINE_SNOOP && snoop_wr_valid_i &&
                        (snoop_wr_all_i || (pred_pa_q[s][63:6] == snoop_wr_pa_line_i))) begin
                        line_dirty_q[s] <= 1'b1;
                    end
                    if (slot_cancel_c[s] || (is_val_slot && val_drop_live_c)) begin
                        drop_delta = drop_delta + 32'd1;
                        if (inflight_q[s] && !is_resp_slot) begin
                            st_q[s] <= ST_CANCEL_DRAIN;
                        end else begin
                            st_q[s]         <= ST_FREE;
                            inflight_q[s]   <= 1'b0;
                            data_ready_q[s] <= 1'b0;
                            attached_q[s]   <= 1'b0;
                        end
                    end else begin
                        case (st_q[s])
                            ST_GATED: begin
                                if (is_issue_slot) begin
                                    st_q[s]       <= ST_IN_FLIGHT;
                                    inflight_q[s] <= 1'b1;
                                end
                            end
                            ST_IN_FLIGHT: begin
                                if (is_resp_slot) begin
                                    inflight_q[s] <= 1'b0;
                                    if (resp_fault_i) begin
                                        st_q[s]    <= ST_FREE;
                                        drop_delta = drop_delta + 32'd1;
                                    end else begin
                                        data_ready_q[s] <= 1'b1;
                                        data_q[s]       <= resp_data_i;
                                        line_ver_q[s]   <= resp_line_ver_i;
                                        if (is_attach_slot) begin
                                            attached_q[s]    <= 1'b1;
                                            rob_idx_q[s]     <= attach_rob_idx_i;
                                            attempt_gen_q[s] <= attach_attempt_gen_i;
                                            st_q[s]          <= ST_ATTACHED;
                                        end else begin
                                            st_q[s] <= ST_READY;
                                        end
                                    end
                                end else if (is_attach_slot) begin
                                    attached_q[s]    <= 1'b1;
                                    rob_idx_q[s]     <= attach_rob_idx_i;
                                    attempt_gen_q[s] <= attach_attempt_gen_i;
                                    st_q[s]          <= ST_ATTACHED;
                                end
                            end
                            ST_READY: begin
                                if (is_val_slot && val_pass_c) begin
                                    st_q[s] <= ST_VALIDATED;
                                end else if (is_attach_slot) begin
                                    attached_q[s]    <= 1'b1;
                                    rob_idx_q[s]     <= attach_rob_idx_i;
                                    attempt_gen_q[s] <= attach_attempt_gen_i;
                                    st_q[s]          <= ST_ATTACHED;
                                end
                            end
                            ST_ATTACHED: begin
                                if (is_resp_slot && inflight_q[s]) begin
                                    inflight_q[s] <= 1'b0;
                                    if (resp_fault_i) begin
                                        st_q[s]         <= ST_FREE;
                                        attached_q[s]   <= 1'b0;
                                        data_ready_q[s] <= 1'b0;
                                        drop_delta      = drop_delta + 32'd1;
                                    end else begin
                                        data_ready_q[s] <= 1'b1;
                                        data_q[s]       <= resp_data_i;
                                        line_ver_q[s]   <= resp_line_ver_i;
                                        st_q[s]         <= ST_READY;
                                    end
                                end else if (is_val_slot && val_pass_c) begin
                                    st_q[s] <= ST_VALIDATED;
                                end
                            end
                            ST_VALIDATED: begin
                                if (is_consume_slot) begin
                                    st_q[s]    <= ST_CONSUMED;
                                    cons_delta = cons_delta + 32'd1;
                                end
                            end
                            default: st_q[s] <= ST_FREE;
                        endcase
                    end
                end
            end

            if (create_ack_o) begin
                created_ctr_q <= created_ctr_q + 32'd1;
            end
            consumed_ctr_q <= consumed_ctr_q + cons_delta;
            dropped_ctr_q  <= dropped_ctr_q + drop_delta;
        end
    end

    assign dbg_state_o       = st_q[dbg_slot_i];
    assign dbg_tok_gen_o     = tok_gen_q[dbg_slot_i];
    assign dbg_inflight_o    = inflight_q[dbg_slot_i];
    assign dbg_data_ready_o  = data_ready_q[dbg_slot_i];
    assign dbg_attached_o    = attached_q[dbg_slot_i];
    assign dbg_pred_va_o     = pred_va_q[dbg_slot_i];

    assign created_ctr_o     = created_ctr_q;
    assign live_ctr_o        = live_cnt_c;
    assign consumed_ctr_o    = consumed_ctr_q;
    assign dropped_ctr_o     = dropped_ctr_q;
    assign draining_ctr_o    = drain_cnt_c;
    assign conservation_ok_o = (created_ctr_q == (live_cnt_c + consumed_ctr_q + dropped_ctr_q));

endmodule

`default_nettype wire
