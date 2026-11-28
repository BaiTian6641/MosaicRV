// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-02: Specialist Predictors & Inbound Memory Controller (IMC).
//
// Properties enforced:
//   * Specialist predictors:
//       - 16-entry PC-indexed last-address + stride chooser trained strictly by
//         validated demand loads (never self-trained by preview, wrong-path, or
//         faulting accesses).
//       - 16-entry store-set dependence hint table (advisory only).
//   * Inbound Memory Controller (MSHR_N=8, DEMAND_RESERVE=3, WAITERS_MAX=4):
//       - Physical-line coalescing keyed strictly by
//         {pa_line, mem_type, req_kind, coh_domain} (never VA or PC).
//       - Preserves up to 4 independent waiters per MSHR with
//         {waiter_id, waiter_gen, is_demand, offset, size, byte_mask}.
//       - Hard demand reservation: preview admission rejects whenever
//         free_mshr <= DEMAND_RESERVE OR preview_inflight >= (MSHR_N - DEMAND_RESERVE)
//         OR preview_budget_i == 0.
//       - Demand joining an in-flight preview promotes MSHR bus priority
//         (demand_promoted) without issuing a duplicate bus transaction.
//       - Partial cancel removes only matching waiter; if all waiters cancel
//         while issued to memory, entry enters ABSORBING until late response
//         completes and frees credit once.
//       - MSHR conservation: accepted_ctr == inflight_cnt + completed_ctr + absorbed_ctr.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_IMC_MUTANT_STARVE_DEMAND
//   - MOSAIC_IMC_MUTANT_VA_MERGE
//   - MOSAIC_IMC_MUTANT_DROP_WAITER

`default_nettype none

module mosaic_imc (
    input  logic         clk_i,
    input  logic         rst_i,

    // Demand predictor training (strictly validated demand loads; never preview)
    input  logic         train_valid_i,
    input  logic         train_is_preview_i,
    input  logic         train_wrong_path_i,
    input  logic         train_fault_i,
    input  logic [63:0]  train_pc_i,
    input  logic [63:0]  train_va_i,

    // Demand predictor query
    input  logic         pred_query_valid_i,
    input  logic [63:0]  pred_query_pc_i,
    // Optional security-domain isolation (Wave 10D-4, default-off)
    input  logic         sec_ctx_flush_i = 1'b0,
    input  logic [31:0]  sec_dom_tag_i   = 32'd0,
    output logic         pred_hit_o,
    output logic [63:0]  pred_va_o,
    output logic [1:0]   pred_conf_o,
    output logic         pred_use_stride_o,

    // 16-entry store-set dependence hint table
    input  logic         ss_train_valid_i,
    input  logic [63:0]  ss_load_pc_i,
    input  logic [7:0]   ss_store_id_i,
    input  logic         ss_clear_i,
    input  logic [63:0]  ss_query_pc_i,
    output logic         ss_hint_valid_o,
    output logic [7:0]   ss_hint_store_id_o,
    output logic [1:0]   ss_hint_conf_o,

    // Demand load request port
    input  logic         dem_req_valid_i,
    input  logic [63:0]  dem_req_pa_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  dem_req_va_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   dem_req_mem_type_i,
    input  logic [1:0]   dem_req_kind_i,
    input  logic [3:0]   dem_req_coh_dom_i,
    input  logic [7:0]   dem_req_waiter_id_i,
    input  logic [3:0]   dem_req_waiter_gen_i,
    input  logic [2:0]   dem_req_size_i,
    input  logic [7:0]   dem_req_byte_mask_i,
    output logic         dem_req_ready_o,
    output logic         dem_coalesced_o,
    output logic         dem_promoted_o,

    // Preview request port (non-blocking)
    input  logic         prev_req_valid_i,
    input  logic         prev_gate_ok_i,
    input  logic [63:0]  prev_req_pa_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  prev_req_va_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   prev_req_mem_type_i,
    input  logic [1:0]   prev_req_kind_i,
    input  logic [3:0]   prev_req_coh_dom_i,
    input  logic [7:0]   prev_req_waiter_id_i,
    input  logic [3:0]   prev_req_waiter_gen_i,
    input  logic [2:0]   prev_req_size_i,
    input  logic [7:0]   prev_req_byte_mask_i,
    input  logic [7:0]   preview_budget_i,
    output logic         prev_accepted_o,
    output logic         prev_coalesced_o,
    output logic         prev_rejected_o,

    // Waiter cancellation port
    input  logic         cancel_valid_i,
    input  logic [7:0]   cancel_id_i,
    input  logic [3:0]   cancel_gen_i,

    // Downstream memory bus interface (64B lines)
    output logic         mem_req_valid_o,
    output logic [2:0]   mem_req_mshr_id_o,
    output logic [63:0]  mem_req_pa_line_o,
    output logic [1:0]   mem_req_mem_type_o,
    output logic [1:0]   mem_req_kind_o,
    output logic [3:0]   mem_req_coh_dom_o,
    output logic         mem_req_demand_prio_o,
    input  logic         mem_req_ready_i,
    input  logic         mem_resp_valid_i,
    input  logic [2:0]   mem_resp_mshr_id_i,
    input  logic [511:0] mem_resp_data_i,
    input  logic         mem_resp_fault_i,

    // Parallel 4-waiter completion delivery
    output logic [3:0]   resp_valid_o,
    output logic [31:0]  resp_waiter_id_o,
    output logic [15:0]  resp_waiter_gen_o,
    output logic [3:0]   resp_is_demand_o,
    output logic [255:0] resp_data_o,
    output logic [31:0]  resp_byte_mask_o,
    output logic [11:0]  resp_size_o,
    output logic [23:0]  resp_offset_o,
    output logic [3:0]   resp_fault_o,
    output logic         resp_demand_promoted_o,

    // QoS, conservation, and observability outputs
    output logic [3:0]   free_mshr_cnt_o,
    output logic [31:0]  inflight_cnt_o,
    output logic [3:0]   preview_inflight_cnt_o,
    output logic [31:0]  accepted_ctr_o,
    output logic [31:0]  completed_ctr_o,
    output logic [31:0]  absorbed_ctr_o,
    output logic         conservation_ok_o,
    output logic [31:0]  waiter_accepted_ctr_o,
    output logic [31:0]  waiter_live_cnt_o,
    output logic [31:0]  waiter_completed_ctr_o,
    output logic [31:0]  waiter_cancelled_ctr_o,
    output logic [15:0]  mshr_state_flat_o,
    output logic [7:0]   mshr_issued_vec_o,
    output logic [7:0]   mshr_waiter_any_vec_o,
    output logic [7:0]   mshr_is_preview_vec_o,
    output logic [7:0]   mshr_demand_promoted_vec_o,
    output logic [31:0]  pred_train_ctr_o,
    output logic [31:0]  prev_drop_ctr_o
);

    localparam int unsigned MSHR_N         = 8;
    localparam int unsigned DEMAND_RESERVE = 3;
    localparam int unsigned PREVIEW_MAX    = MSHR_N - DEMAND_RESERVE;
    localparam int unsigned WAITERS_MAX    = 4;
    localparam int unsigned PRED_ENTRIES   = 16;
    localparam int unsigned SS_ENTRIES     = 16;

    localparam logic [1:0] MSHR_FREE      = 2'd0;
    localparam logic [1:0] MSHR_IN_FLIGHT = 2'd1;
    localparam logic [1:0] MSHR_ABSORBING = 2'd2;

`ifdef MOSAIC_IMC_MUTANT_STARVE_DEMAND
    localparam logic MUT_STARVE_DEMAND = 1'b1;
`else
    localparam logic MUT_STARVE_DEMAND = 1'b0;
`endif

`ifdef MOSAIC_IMC_MUTANT_VA_MERGE
    localparam logic MUT_VA_MERGE = 1'b1;
`else
    localparam logic MUT_VA_MERGE = 1'b0;
`endif

`ifdef MOSAIC_IMC_MUTANT_DROP_WAITER
    localparam logic MUT_DROP_WAITER = 1'b1;
`else
    localparam logic MUT_DROP_WAITER = 1'b0;
`endif

`ifdef MOSAIC_QMAP_MUTANT_CROSS_DOM
    localparam logic MUT_CROSS_DOM = 1'b1;
`else
    localparam logic MUT_CROSS_DOM = 1'b0;
`endif

    // ------------------------------------------------------------------
    // 1. Specialist Predictors (Last-Address + Stride Chooser & Store-Set)
    // ------------------------------------------------------------------
    logic [PRED_ENTRIES-1:0] p_valid_q;
    logic [59:0]             p_tag_q    [0:PRED_ENTRIES-1];  // {pc[63:5], pc[0]}
    logic [31:0]             p_sec_dom_q[0:PRED_ENTRIES-1];
    logic [63:0]             p_last_va_q[0:PRED_ENTRIES-1];
    logic [31:0]             p_stride_q [0:PRED_ENTRIES-1];
    logic [1:0]              p_conf_q   [0:PRED_ENTRIES-1];

    logic [SS_ENTRIES-1:0]   ss_valid_q;
    logic [59:0]             ss_tag_q   [0:SS_ENTRIES-1];
    logic [7:0]              ss_stid_q  [0:SS_ENTRIES-1];
    logic [1:0]              ss_conf_q  [0:SS_ENTRIES-1];

    logic [3:0]  pq_idx_c, pt_idx_c, sq_idx_c, st_idx_c;
    logic [59:0] pq_tag_c, pt_tag_c, sq_tag_c, st_tag_c;
    logic        p_match_c, p_use_stride_c;
    logic        ss_match_c;

    assign pq_idx_c = pred_query_pc_i[4:1];
    assign pt_idx_c = train_pc_i[4:1];
    assign sq_idx_c = ss_query_pc_i[4:1];
    assign st_idx_c = ss_load_pc_i[4:1];

    assign pq_tag_c = {pred_query_pc_i[63:5], pred_query_pc_i[0]};
    assign pt_tag_c = {train_pc_i[63:5],      train_pc_i[0]};
    assign sq_tag_c = {ss_query_pc_i[63:5],   ss_query_pc_i[0]};
    assign st_tag_c = {ss_load_pc_i[63:5],    ss_load_pc_i[0]};

    always_comb begin : pred_lookup_comb
        p_match_c = pred_query_valid_i && p_valid_q[pq_idx_c] && (p_tag_q[pq_idx_c] == pq_tag_c) &&
                    (MUT_CROSS_DOM || (!sec_ctx_flush_i && (p_sec_dom_q[pq_idx_c] == sec_dom_tag_i)));
        p_use_stride_c = p_match_c && (p_conf_q[pq_idx_c] >= 2'd2) && (p_stride_q[pq_idx_c] != 32'd0);

        pred_hit_o        = p_match_c;
        pred_conf_o       = p_match_c ? p_conf_q[pq_idx_c] : 2'd0;
        pred_use_stride_o = p_use_stride_c;
        pred_va_o         = !p_match_c ? 64'd0 :
                            (p_use_stride_c
                                ? (p_last_va_q[pq_idx_c] + {{32{p_stride_q[pq_idx_c][31]}}, p_stride_q[pq_idx_c]})
                                : p_last_va_q[pq_idx_c]);

        ss_match_c        = ss_valid_q[sq_idx_c] && (ss_tag_q[sq_idx_c] == sq_tag_c);
        ss_hint_valid_o   = ss_match_c;
        ss_hint_store_id_o= ss_match_c ? ss_stid_q[sq_idx_c] : 8'd0;
        ss_hint_conf_o    = ss_match_c ? ss_conf_q[sq_idx_c] : 2'd0;
    end

    logic               pt_elig_c;
    logic signed [63:0] pt_diff64_c;
    logic [31:0]        pt_stride32_c;
    logic               pt_stride_fits_c;

    always_comb begin : pred_train_comb
        // Preview, wrong-path, and faulting loads NEVER train the demand predictor
        pt_elig_c        = train_valid_i && !train_is_preview_i && !train_wrong_path_i && !train_fault_i;
        pt_diff64_c      = $signed(train_va_i) - $signed(p_last_va_q[pt_idx_c]);
        pt_stride32_c    = pt_diff64_c[31:0];
        pt_stride_fits_c = (pt_diff64_c[63:31] == {33{pt_diff64_c[31]}});
    end

    // ------------------------------------------------------------------
    // 2. Inbound Memory Controller MSHR Table (8 MSHRs x 4 Waiters)
    // ------------------------------------------------------------------
    logic [1:0]  m_state_q          [0:MSHR_N-1];
    logic [57:0] m_pa_line_q        [0:MSHR_N-1];
    logic [57:0] m_va_line_q        [0:MSHR_N-1];
    logic [1:0]  m_mem_type_q       [0:MSHR_N-1];
    logic [1:0]  m_req_kind_q       [0:MSHR_N-1];
    logic [3:0]  m_coh_dom_q        [0:MSHR_N-1];
    logic        m_issued_q         [0:MSHR_N-1];
    logic        m_is_preview_q     [0:MSHR_N-1];
    logic        m_demand_promoted_q[0:MSHR_N-1];

    logic [3:0]  w_valid_q     [0:MSHR_N-1];
    logic [7:0]  w_id_q        [0:MSHR_N-1][0:WAITERS_MAX-1];
    logic [3:0]  w_gen_q       [0:MSHR_N-1][0:WAITERS_MAX-1];
    logic [3:0]  w_is_demand_q [0:MSHR_N-1];
    logic [5:0]  w_offset_q    [0:MSHR_N-1][0:WAITERS_MAX-1];
    logic [2:0]  w_size_q      [0:MSHR_N-1][0:WAITERS_MAX-1];
    logic [7:0]  w_byte_mask_q [0:MSHR_N-1][0:WAITERS_MAX-1];

    logic [31:0] accepted_ctr_q;
    logic [31:0] completed_ctr_q;
    logic [31:0] absorbed_ctr_q;
    logic [31:0] waiter_accepted_ctr_q;
    logic [31:0] waiter_completed_ctr_q;
    logic [31:0] waiter_cancelled_ctr_q;
    logic [31:0] pred_train_ctr_q;
    logic [31:0] prev_drop_ctr_q;

    // Derived keys
    logic [57:0] dem_pa_line_c, dem_va_line_c;
    logic [5:0]  dem_offset_c;
    logic [57:0] prev_pa_line_c, prev_va_line_c;
    logic [5:0]  prev_offset_c;

    assign dem_pa_line_c  = dem_req_pa_i[63:6];
    assign dem_va_line_c  = dem_req_va_i[63:6];
    assign dem_offset_c   = dem_req_pa_i[5:0];
    assign prev_pa_line_c = prev_req_pa_i[63:6];
    assign prev_va_line_c = prev_req_va_i[63:6];
    assign prev_offset_c  = prev_req_pa_i[5:0];

    // MSHR occupancy & waiter counts
    logic [3:0]  free_mshr_c;
    logic [3:0]  preview_inflight_c;
    logic [31:0] inflight_cnt_c;
    logic [31:0] waiter_live_cnt_c;
    logic [7:0]  m_completing_c;
    logic [3:0]  w_cancel_mask_c [0:MSHR_N-1];

    always_comb begin : mshr_stats_comb
        free_mshr_c        = 4'd0;
        preview_inflight_c = 4'd0;
        inflight_cnt_c     = 32'd0;
        waiter_live_cnt_c  = 32'd0;
        m_completing_c     = 8'd0;

        for (int unsigned m = 0; m < MSHR_N; m++) begin
            if (m_state_q[m] == MSHR_FREE) begin
                free_mshr_c = free_mshr_c + 4'd1;
            end else begin
                inflight_cnt_c = inflight_cnt_c + 32'd1;
                if (m_is_preview_q[m]) begin
                    preview_inflight_c = preview_inflight_c + 4'd1;
                end
            end

            for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                if (w_valid_q[m][w]) begin
                    waiter_live_cnt_c = waiter_live_cnt_c + 32'd1;
                end
            end

            if (mem_resp_valid_i && (mem_resp_mshr_id_i == m[2:0]) &&
                (m_state_q[m] != MSHR_FREE) && m_issued_q[m]) begin
                m_completing_c[m] = 1'b1;
            end

            w_cancel_mask_c[m] = 4'b0000;
            if (cancel_valid_i && (m_state_q[m] == MSHR_IN_FLIGHT)) begin
                for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                    if (w_valid_q[m][w] && (w_id_q[m][w] == cancel_id_i) &&
                        (w_gen_q[m][w] == cancel_gen_i)) begin
                        w_cancel_mask_c[m][w] = 1'b1;
                    end
                end
                if (MUT_DROP_WAITER && (w_cancel_mask_c[m] != 4'b0000)) begin
                    w_cancel_mask_c[m] = w_valid_q[m];
                end
            end
        end
    end

    // Bus issue arbitration (demand / demand_promoted strictly prioritized over preview)
    logic       issue_found_c;
    logic [2:0] issue_idx_c;

    always_comb begin : bus_arb_comb
        issue_found_c = 1'b0;
        issue_idx_c   = 3'd0;

        for (int unsigned m = 0; m < MSHR_N; m++) begin
            if (!issue_found_c && (m_state_q[m] == MSHR_IN_FLIGHT) && !m_issued_q[m] &&
                m_demand_promoted_q[m]) begin
                issue_found_c = 1'b1;
                issue_idx_c   = m[2:0];
            end
        end
        for (int unsigned m = 0; m < MSHR_N; m++) begin
            if (!issue_found_c && (m_state_q[m] == MSHR_IN_FLIGHT) && !m_issued_q[m]) begin
                issue_found_c = 1'b1;
                issue_idx_c   = m[2:0];
            end
        end
    end

    assign mem_req_valid_o       = issue_found_c;
    assign mem_req_mshr_id_o     = issue_idx_c;
    assign mem_req_pa_line_o     = {m_pa_line_q[issue_idx_c], 6'b000000};
    assign mem_req_mem_type_o    = m_mem_type_q[issue_idx_c];
    assign mem_req_kind_o        = m_req_kind_q[issue_idx_c];
    assign mem_req_coh_dom_o     = m_coh_dom_q[issue_idx_c];
    assign mem_req_demand_prio_o = m_demand_promoted_q[issue_idx_c];

    // Demand & Preview admission / coalescing decisions
    logic       dem_coal_found_c;
    logic [2:0] dem_coal_idx_c;
    logic [1:0] dem_coal_wslot_c;
    logic       dem_coal_wslot_ok_c;
    logic       dem_free_found_c;
    logic [2:0] dem_free_idx_c;
    logic       dem_accept_c;
    logic       dem_alloc_c;

    logic       prev_coal_found_c;
    logic [2:0] prev_coal_idx_c;
    logic [1:0] prev_coal_wslot_c;
    logic       prev_coal_wslot_ok_c;
    logic       prev_free_found_c;
    logic [2:0] prev_free_idx_c;
    logic       prev_same_as_dem_new_c;
    logic       prev_quota_ok_c;
    logic       prev_accept_c;
    logic       prev_alloc_c;
    logic       prev_coal_on_dem_new_c;

    always_comb begin : admit_comb
        dem_coal_found_c    = 1'b0;
        dem_coal_idx_c      = 3'd0;
        dem_coal_wslot_c    = 2'd0;
        dem_coal_wslot_ok_c = 1'b0;
        dem_free_found_c    = 1'b0;
        dem_free_idx_c      = 3'd0;
        dem_accept_c        = 1'b0;
        dem_alloc_c         = 1'b0;

        prev_coal_found_c      = 1'b0;
        prev_coal_idx_c        = 3'd0;
        prev_coal_wslot_c      = 2'd0;
        prev_coal_wslot_ok_c   = 1'b0;
        prev_free_found_c      = 1'b0;
        prev_free_idx_c        = 3'd0;
        prev_same_as_dem_new_c = 1'b0;
        prev_quota_ok_c        = 1'b0;
        prev_accept_c          = 1'b0;
        prev_alloc_c           = 1'b0;
        prev_coal_on_dem_new_c = 1'b0;

        // 1. Demand lookup & allocation
        for (int unsigned m = 0; m < MSHR_N; m++) begin
            logic key_hit_d;
            if (MUT_VA_MERGE) begin
                key_hit_d = (m_state_q[m] == MSHR_IN_FLIGHT) && !m_completing_c[m] &&
                            (m_va_line_q[m]  == dem_va_line_c) &&
                            (m_mem_type_q[m] == dem_req_mem_type_i) &&
                            (m_req_kind_q[m] == dem_req_kind_i) &&
                            (m_coh_dom_q[m]  == dem_req_coh_dom_i);
            end else begin
                key_hit_d = (m_state_q[m] == MSHR_IN_FLIGHT) && !m_completing_c[m] &&
                            (m_pa_line_q[m]  == dem_pa_line_c) &&
                            (m_mem_type_q[m] == dem_req_mem_type_i) &&
                            (m_req_kind_q[m] == dem_req_kind_i) &&
                            (m_coh_dom_q[m]  == dem_req_coh_dom_i);
            end
            if (!dem_coal_found_c && key_hit_d) begin
                dem_coal_found_c = 1'b1;
                dem_coal_idx_c   = m[2:0];
                for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                    if (!dem_coal_wslot_ok_c && !w_valid_q[m][w]) begin
                        dem_coal_wslot_ok_c = 1'b1;
                        dem_coal_wslot_c    = w[1:0];
                    end
                end
            end
            if (!dem_free_found_c && (m_state_q[m] == MSHR_FREE)) begin
                dem_free_found_c = 1'b1;
                dem_free_idx_c   = m[2:0];
            end
        end

        if (dem_req_valid_i) begin
            if (dem_coal_found_c) begin
                dem_accept_c = dem_coal_wslot_ok_c;
            end else if (dem_free_found_c) begin
                dem_accept_c = 1'b1;
                dem_alloc_c  = 1'b1;
            end
        end

        // 2. Preview lookup & allocation (subject to hard demand reservation)
        if (MUT_STARVE_DEMAND) begin
            prev_quota_ok_c = (preview_budget_i != 8'd0);
        end else begin
            prev_quota_ok_c = (preview_budget_i != 8'd0) &&
                              (free_mshr_c > DEMAND_RESERVE[3:0]) &&
                              (preview_inflight_c < PREVIEW_MAX[3:0]);
        end

        for (int unsigned m = 0; m < MSHR_N; m++) begin
            logic key_hit_p;
            if (MUT_VA_MERGE) begin
                key_hit_p = (m_state_q[m] == MSHR_IN_FLIGHT) && !m_completing_c[m] &&
                            (m_va_line_q[m]  == prev_va_line_c) &&
                            (m_mem_type_q[m] == prev_req_mem_type_i) &&
                            (m_req_kind_q[m] == prev_req_kind_i) &&
                            (m_coh_dom_q[m]  == prev_req_coh_dom_i);
            end else begin
                key_hit_p = (m_state_q[m] == MSHR_IN_FLIGHT) && !m_completing_c[m] &&
                            (m_pa_line_q[m]  == prev_pa_line_c) &&
                            (m_mem_type_q[m] == prev_req_mem_type_i) &&
                            (m_req_kind_q[m] == prev_req_kind_i) &&
                            (m_coh_dom_q[m]  == prev_req_coh_dom_i);
            end
            if (!prev_coal_found_c && key_hit_p) begin
                prev_coal_found_c = 1'b1;
                prev_coal_idx_c   = m[2:0];
                for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                    // Avoid colliding with a simultaneous demand coalesce into same slot
                    if (!prev_coal_wslot_ok_c && !w_valid_q[m][w] &&
                        !(dem_accept_c && dem_coal_found_c && (dem_coal_idx_c == m[2:0]) &&
                          (dem_coal_wslot_c == w[1:0]))) begin
                        prev_coal_wslot_ok_c = 1'b1;
                        prev_coal_wslot_c    = w[1:0];
                    end
                end
            end
            if (!prev_free_found_c && (m_state_q[m] == MSHR_FREE) &&
                !(dem_alloc_c && (dem_free_idx_c == m[2:0]))) begin
                prev_free_found_c = 1'b1;
                prev_free_idx_c   = m[2:0];
            end
        end

        if (MUT_VA_MERGE) begin
            prev_same_as_dem_new_c = dem_alloc_c &&
                                     (dem_va_line_c       == prev_va_line_c) &&
                                     (dem_req_mem_type_i  == prev_req_mem_type_i) &&
                                     (dem_req_kind_i      == prev_req_kind_i) &&
                                     (dem_req_coh_dom_i   == prev_req_coh_dom_i);
        end else begin
            prev_same_as_dem_new_c = dem_alloc_c &&
                                     (dem_pa_line_c       == prev_pa_line_c) &&
                                     (dem_req_mem_type_i  == prev_req_mem_type_i) &&
                                     (dem_req_kind_i      == prev_req_kind_i) &&
                                     (dem_req_coh_dom_i   == prev_req_coh_dom_i);
        end

        if (prev_req_valid_i && prev_gate_ok_i && prev_quota_ok_c) begin
            if (prev_coal_found_c) begin
                prev_accept_c = prev_coal_wslot_ok_c;
            end else if (prev_same_as_dem_new_c) begin
                prev_accept_c          = 1'b1;
                prev_coal_on_dem_new_c = 1'b1;
            end else if (prev_free_found_c) begin
                if (MUT_STARVE_DEMAND || ((free_mshr_c - {3'd0, dem_alloc_c}) > DEMAND_RESERVE[3:0])) begin
                    prev_accept_c = 1'b1;
                    prev_alloc_c  = 1'b1;
                end
            end
        end
    end

    assign dem_req_ready_o  = dem_coal_found_c ? dem_coal_wslot_ok_c : dem_free_found_c;
    assign dem_coalesced_o  = dem_accept_c && dem_coal_found_c;
    assign dem_promoted_o   = dem_accept_c && dem_coal_found_c && !m_demand_promoted_q[dem_coal_idx_c];

    assign prev_accepted_o  = prev_accept_c;
    assign prev_coalesced_o = prev_accept_c && (prev_coal_found_c || prev_coal_on_dem_new_c);
    assign prev_rejected_o  = prev_req_valid_i && !prev_accept_c;

    // ------------------------------------------------------------------
    // 3. Response Delivery on mem_resp_valid_i
    // ------------------------------------------------------------------
    logic [3:0]   resp_valid_c;
    logic [31:0]  resp_wid_c;
    logic [15:0]  resp_wgen_c;
    logic [3:0]   resp_is_dem_c;
    logic [255:0] resp_data_c;
    logic [31:0]  resp_bmask_c;
    logic [11:0]  resp_size_c;
    logic [23:0]  resp_off_c;
    logic [3:0]   resp_fault_c;
    logic         resp_dem_prom_c;

    always_comb begin : resp_comb
        resp_valid_c    = 4'd0;
        resp_wid_c      = 32'd0;
        resp_wgen_c     = 16'd0;
        resp_is_dem_c   = 4'd0;
        resp_data_c     = 256'd0;
        resp_bmask_c    = 32'd0;
        resp_size_c     = 12'd0;
        resp_off_c      = 24'd0;
        resp_fault_c    = 4'd0;
        resp_dem_prom_c = 1'b0;

        if (mem_resp_valid_i && (m_state_q[mem_resp_mshr_id_i] == MSHR_IN_FLIGHT) &&
            m_issued_q[mem_resp_mshr_id_i]) begin
            resp_dem_prom_c = m_demand_promoted_q[mem_resp_mshr_id_i];
            for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                if (w_valid_q[mem_resp_mshr_id_i][w] && !w_cancel_mask_c[mem_resp_mshr_id_i][w]) begin
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [511:0] shifted_line;
                    /* verilator lint_on UNUSEDSIGNAL */
                    logic [63:0]  ext_word;
                    shifted_line = mem_resp_data_i >> {w_offset_q[mem_resp_mshr_id_i][w], 3'b000};
                    case (w_size_q[mem_resp_mshr_id_i][w])
                        3'd0:    ext_word = {56'd0, shifted_line[7:0]};
                        3'd1:    ext_word = {48'd0, shifted_line[15:0]};
                        3'd2:    ext_word = {32'd0, shifted_line[31:0]};
                        default: ext_word = shifted_line[63:0];
                    endcase
                    resp_valid_c[w]              = 1'b1;
                    resp_wid_c[w*8 +: 8]         = w_id_q[mem_resp_mshr_id_i][w];
                    resp_wgen_c[w*4 +: 4]        = w_gen_q[mem_resp_mshr_id_i][w];
                    resp_is_dem_c[w]             = w_is_demand_q[mem_resp_mshr_id_i][w];
                    resp_data_c[w*64 +: 64]      = mem_resp_fault_i ? 64'd0 : ext_word;
                    resp_bmask_c[w*8 +: 8]       = w_byte_mask_q[mem_resp_mshr_id_i][w];
                    resp_size_c[w*3 +: 3]        = w_size_q[mem_resp_mshr_id_i][w];
                    resp_off_c[w*6 +: 6]         = w_offset_q[mem_resp_mshr_id_i][w];
                    resp_fault_c[w]              = mem_resp_fault_i;
                end
            end
        end
    end

    assign resp_valid_o           = resp_valid_c;
    assign resp_waiter_id_o       = resp_wid_c;
    assign resp_waiter_gen_o      = resp_wgen_c;
    assign resp_is_demand_o       = resp_is_dem_c;
    assign resp_data_o            = resp_data_c;
    assign resp_byte_mask_o       = resp_bmask_c;
    assign resp_size_o            = resp_size_c;
    assign resp_offset_o          = resp_off_c;
    assign resp_fault_o           = resp_fault_c;
    assign resp_demand_promoted_o = resp_dem_prom_c;

    // ------------------------------------------------------------------
    // 4. Next-state & Conservation Counters
    // ------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : seq_state
        if (rst_i) begin
            p_valid_q              <= {PRED_ENTRIES{1'b0}};
            ss_valid_q             <= {SS_ENTRIES{1'b0}};
            accepted_ctr_q         <= 32'd0;
            completed_ctr_q        <= 32'd0;
            absorbed_ctr_q         <= 32'd0;
            waiter_accepted_ctr_q  <= 32'd0;
            waiter_completed_ctr_q <= 32'd0;
            waiter_cancelled_ctr_q <= 32'd0;
            pred_train_ctr_q       <= 32'd0;
            prev_drop_ctr_q        <= 32'd0;

            for (int unsigned i = 0; i < PRED_ENTRIES; i++) begin
                p_tag_q[i]     <= 60'd0;
                p_sec_dom_q[i] <= 32'd0;
                p_last_va_q[i] <= 64'd0;
                p_stride_q[i]  <= 32'd0;
                p_conf_q[i]    <= 2'd0;
            end
            for (int unsigned i = 0; i < SS_ENTRIES; i++) begin
                ss_tag_q[i]  <= 60'd0;
                ss_stid_q[i] <= 8'd0;
                ss_conf_q[i] <= 2'd0;
            end
            for (int unsigned m = 0; m < MSHR_N; m++) begin
                m_state_q[m]           <= MSHR_FREE;
                m_pa_line_q[m]         <= 58'd0;
                m_va_line_q[m]         <= 58'd0;
                m_mem_type_q[m]        <= 2'd0;
                m_req_kind_q[m]        <= 2'd0;
                m_coh_dom_q[m]         <= 4'd0;
                m_issued_q[m]          <= 1'b0;
                m_is_preview_q[m]      <= 1'b0;
                m_demand_promoted_q[m] <= 1'b0;
                w_valid_q[m]           <= 4'b0000;
                w_is_demand_q[m]       <= 4'b0000;
                for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                    w_id_q[m][w]        <= 8'd0;
                    w_gen_q[m][w]       <= 4'd0;
                    w_offset_q[m][w]    <= 6'd0;
                    w_size_q[m][w]      <= 3'd0;
                    w_byte_mask_q[m][w] <= 8'd0;
                end
            end
        end else begin
            // Specialist predictor training (demand only)
            if (sec_ctx_flush_i && !MUT_CROSS_DOM) begin
                p_valid_q <= {PRED_ENTRIES{1'b0}};
            end else if (pt_elig_c) begin
                pred_train_ctr_q <= pred_train_ctr_q + 32'd1;
                if (p_valid_q[pt_idx_c] && (p_tag_q[pt_idx_c] == pt_tag_c) &&
                    (MUT_CROSS_DOM || (p_sec_dom_q[pt_idx_c] == sec_dom_tag_i))) begin
                    p_last_va_q[pt_idx_c] <= train_va_i;
                    if (pt_stride_fits_c) begin
                        if ((p_conf_q[pt_idx_c] != 2'd0) && (pt_stride32_c == p_stride_q[pt_idx_c])) begin
                            if (p_conf_q[pt_idx_c] != 2'd3) begin
                                p_conf_q[pt_idx_c] <= p_conf_q[pt_idx_c] + 2'd1;
                            end
                        end else if (p_conf_q[pt_idx_c] <= 2'd1) begin
                            p_stride_q[pt_idx_c] <= pt_stride32_c;
                            p_conf_q[pt_idx_c]   <= 2'd1;
                        end else begin
                            p_conf_q[pt_idx_c]   <= p_conf_q[pt_idx_c] - 2'd1;
                        end
                    end else begin
                        p_stride_q[pt_idx_c] <= 32'd0;
                        p_conf_q[pt_idx_c]   <= 2'd0;
                    end
                end else begin
                    p_valid_q[pt_idx_c]   <= 1'b1;
                    p_tag_q[pt_idx_c]     <= pt_tag_c;
                    p_sec_dom_q[pt_idx_c] <= sec_dom_tag_i;
                    p_last_va_q[pt_idx_c] <= train_va_i;
                    p_stride_q[pt_idx_c]  <= 32'd0;
                    p_conf_q[pt_idx_c]    <= 2'd0;
                end
            end

            // Store-set dependence table update/clear
            if (ss_clear_i) begin
                ss_valid_q <= {SS_ENTRIES{1'b0}};
            end else if (ss_train_valid_i) begin
                if (ss_valid_q[st_idx_c] && (ss_tag_q[st_idx_c] == st_tag_c) &&
                    (ss_stid_q[st_idx_c] == ss_store_id_i)) begin
                    if (ss_conf_q[st_idx_c] != 2'd3) begin
                        ss_conf_q[st_idx_c] <= ss_conf_q[st_idx_c] + 2'd1;
                    end
                end else begin
                    ss_valid_q[st_idx_c] <= 1'b1;
                    ss_tag_q[st_idx_c]   <= st_tag_c;
                    ss_stid_q[st_idx_c]  <= ss_store_id_i;
                    ss_conf_q[st_idx_c]  <= 2'd1;
                end
            end

            // MSHR updates per slot
            for (int unsigned m = 0; m < MSHR_N; m++) begin
                logic       issued_now;
                logic [3:0] next_w_valid;
                logic       dem_joins_m;
                logic       prev_joins_m;

                issued_now   = m_issued_q[m] ||
                               (mem_req_valid_o && mem_req_ready_i && (issue_idx_c == m[2:0]));
                next_w_valid = w_valid_q[m] & ~w_cancel_mask_c[m];
                dem_joins_m  = dem_accept_c && dem_coal_found_c && (dem_coal_idx_c == m[2:0]);
                prev_joins_m = prev_accept_c && prev_coal_found_c && (prev_coal_idx_c == m[2:0]);

                if (m_state_q[m] == MSHR_FREE) begin
                    if (dem_alloc_c && (dem_free_idx_c == m[2:0])) begin
                        m_state_q[m]           <= MSHR_IN_FLIGHT;
                        m_pa_line_q[m]         <= dem_pa_line_c;
                        m_va_line_q[m]         <= dem_va_line_c;
                        m_mem_type_q[m]        <= dem_req_mem_type_i;
                        m_req_kind_q[m]        <= dem_req_kind_i;
                        m_coh_dom_q[m]         <= dem_req_coh_dom_i;
                        m_issued_q[m]          <= 1'b0;
                        m_is_preview_q[m]      <= 1'b0;
                        m_demand_promoted_q[m] <= 1'b1;
                        w_valid_q[m]           <= prev_coal_on_dem_new_c ? 4'b0011 : 4'b0001;
                        w_is_demand_q[m]       <= 4'b0001;
                        w_id_q[m][0]           <= dem_req_waiter_id_i;
                        w_gen_q[m][0]          <= dem_req_waiter_gen_i;
                        w_offset_q[m][0]       <= dem_offset_c;
                        w_size_q[m][0]         <= dem_req_size_i;
                        w_byte_mask_q[m][0]    <= dem_req_byte_mask_i;
                        if (prev_coal_on_dem_new_c) begin
                            w_id_q[m][1]        <= prev_req_waiter_id_i;
                            w_gen_q[m][1]       <= prev_req_waiter_gen_i;
                            w_offset_q[m][1]    <= prev_offset_c;
                            w_size_q[m][1]      <= prev_req_size_i;
                            w_byte_mask_q[m][1] <= prev_req_byte_mask_i;
                        end
                    end else if (prev_alloc_c && (prev_free_idx_c == m[2:0])) begin
                        m_state_q[m]           <= MSHR_IN_FLIGHT;
                        m_pa_line_q[m]         <= prev_pa_line_c;
                        m_va_line_q[m]         <= prev_va_line_c;
                        m_mem_type_q[m]        <= prev_req_mem_type_i;
                        m_req_kind_q[m]        <= prev_req_kind_i;
                        m_coh_dom_q[m]         <= prev_req_coh_dom_i;
                        m_issued_q[m]          <= 1'b0;
                        m_is_preview_q[m]      <= 1'b1;
                        m_demand_promoted_q[m] <= 1'b0;
                        w_valid_q[m]           <= 4'b0001;
                        w_is_demand_q[m]       <= 4'b0000;
                        w_id_q[m][0]           <= prev_req_waiter_id_i;
                        w_gen_q[m][0]          <= prev_req_waiter_gen_i;
                        w_offset_q[m][0]       <= prev_offset_c;
                        w_size_q[m][0]         <= prev_req_size_i;
                        w_byte_mask_q[m][0]    <= prev_req_byte_mask_i;
                    end
                end else if (m_state_q[m] == MSHR_IN_FLIGHT) begin
                    if (m_completing_c[m]) begin
                        m_state_q[m]           <= MSHR_FREE;
                        m_issued_q[m]          <= 1'b0;
                        m_is_preview_q[m]      <= 1'b0;
                        m_demand_promoted_q[m] <= 1'b0;
                        w_valid_q[m]           <= 4'b0000;
                        w_is_demand_q[m]       <= 4'b0000;
                    end else begin
                        if (dem_joins_m) begin
                            next_w_valid[dem_coal_wslot_c]          = 1'b1;
                            w_is_demand_q[m][dem_coal_wslot_c]      <= 1'b1;
                            w_id_q[m][dem_coal_wslot_c]             <= dem_req_waiter_id_i;
                            w_gen_q[m][dem_coal_wslot_c]            <= dem_req_waiter_gen_i;
                            w_offset_q[m][dem_coal_wslot_c]         <= dem_offset_c;
                            w_size_q[m][dem_coal_wslot_c]           <= dem_req_size_i;
                            w_byte_mask_q[m][dem_coal_wslot_c]      <= dem_req_byte_mask_i;
                            m_demand_promoted_q[m]                  <= 1'b1;
                        end
                        if (prev_joins_m) begin
                            next_w_valid[prev_coal_wslot_c]         = 1'b1;
                            w_is_demand_q[m][prev_coal_wslot_c]     <= 1'b0;
                            w_id_q[m][prev_coal_wslot_c]            <= prev_req_waiter_id_i;
                            w_gen_q[m][prev_coal_wslot_c]           <= prev_req_waiter_gen_i;
                            w_offset_q[m][prev_coal_wslot_c]        <= prev_offset_c;
                            w_size_q[m][prev_coal_wslot_c]          <= prev_req_size_i;
                            w_byte_mask_q[m][prev_coal_wslot_c]     <= prev_req_byte_mask_i;
                        end

                        for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                            if (w_cancel_mask_c[m][w]) begin
                                w_is_demand_q[m][w] <= 1'b0;
                            end
                        end

                        if (next_w_valid == 4'b0000) begin
                            w_valid_q[m] <= 4'b0000;
                            if (issued_now) begin
                                m_state_q[m]  <= MSHR_ABSORBING;
                                m_issued_q[m] <= 1'b1;
                            end else begin
                                m_state_q[m]           <= MSHR_FREE;
                                m_issued_q[m]          <= 1'b0;
                                m_is_preview_q[m]      <= 1'b0;
                                m_demand_promoted_q[m] <= 1'b0;
                            end
                        end else begin
                            w_valid_q[m]  <= next_w_valid;
                            m_issued_q[m] <= issued_now;
                        end
                    end
                end else begin
                    // MSHR_ABSORBING
                    if (m_completing_c[m]) begin
                        m_state_q[m]           <= MSHR_FREE;
                        m_issued_q[m]          <= 1'b0;
                        m_is_preview_q[m]      <= 1'b0;
                        m_demand_promoted_q[m] <= 1'b0;
                        w_valid_q[m]           <= 4'b0000;
                    end
                end
            end

            // Conservation counters (MSHR-level & waiter-level)
            begin
                logic [31:0] acc_delta;
                logic [31:0] cmp_delta;
                logic [31:0] abs_delta;
                logic [31:0] w_acc_delta;
                logic [31:0] w_cmp_delta;
                logic [31:0] w_can_delta;

                acc_delta   = (dem_alloc_c ? 32'd1 : 32'd0) + (prev_alloc_c ? 32'd1 : 32'd0);
                cmp_delta   = 32'd0;
                abs_delta   = 32'd0;
                w_acc_delta = (dem_accept_c ? 32'd1 : 32'd0) + (prev_accept_c ? 32'd1 : 32'd0);
                w_cmp_delta = 32'd0;
                w_can_delta = 32'd0;

                for (int unsigned m = 0; m < MSHR_N; m++) begin
                    logic       issued_now_m;
                    logic [3:0] rem_w_m;
                    issued_now_m = m_issued_q[m] ||
                                   (mem_req_valid_o && mem_req_ready_i && (issue_idx_c == m[2:0]));
                    rem_w_m      = w_valid_q[m] & ~w_cancel_mask_c[m];

                    for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                        if (w_cancel_mask_c[m][w]) begin
                            w_can_delta = w_can_delta + 32'd1;
                        end
                    end

                    if (m_state_q[m] == MSHR_IN_FLIGHT) begin
                        if (m_completing_c[m]) begin
                            if (rem_w_m != 4'b0000) begin
                                cmp_delta = cmp_delta + 32'd1;
                                for (int unsigned w = 0; w < WAITERS_MAX; w++) begin
                                    if (rem_w_m[w]) begin
                                        w_cmp_delta = w_cmp_delta + 32'd1;
                                    end
                                end
                            end else begin
                                abs_delta = abs_delta + 32'd1;
                            end
                        end else if ((rem_w_m == 4'b0000) &&
                                     !(dem_accept_c && dem_coal_found_c && (dem_coal_idx_c == m[2:0])) &&
                                     !(prev_accept_c && prev_coal_found_c && (prev_coal_idx_c == m[2:0])) &&
                                     !issued_now_m) begin
                            abs_delta = abs_delta + 32'd1;
                        end
                    end else if (m_state_q[m] == MSHR_ABSORBING) begin
                        if (m_completing_c[m]) begin
                            abs_delta = abs_delta + 32'd1;
                        end
                    end
                end

                accepted_ctr_q         <= accepted_ctr_q + acc_delta;
                completed_ctr_q        <= completed_ctr_q + cmp_delta;
                absorbed_ctr_q         <= absorbed_ctr_q + abs_delta;
                waiter_accepted_ctr_q  <= waiter_accepted_ctr_q + w_acc_delta;
                waiter_completed_ctr_q <= waiter_completed_ctr_q + w_cmp_delta;
                waiter_cancelled_ctr_q <= waiter_cancelled_ctr_q + w_can_delta;
            end

            if (prev_rejected_o) begin
                prev_drop_ctr_q <= prev_drop_ctr_q + 32'd1;
            end
        end
    end

    // Outputs
    assign free_mshr_cnt_o        = free_mshr_c;
    assign inflight_cnt_o         = inflight_cnt_c;
    assign preview_inflight_cnt_o = preview_inflight_c;
    assign accepted_ctr_o         = accepted_ctr_q;
    assign completed_ctr_o        = completed_ctr_q;
    assign absorbed_ctr_o         = absorbed_ctr_q;
    assign conservation_ok_o      = (accepted_ctr_q == (inflight_cnt_c + completed_ctr_q + absorbed_ctr_q));
    assign waiter_accepted_ctr_o  = waiter_accepted_ctr_q;
    assign waiter_live_cnt_o      = waiter_live_cnt_c;
    assign waiter_completed_ctr_o = waiter_completed_ctr_q;
    assign waiter_cancelled_ctr_o = waiter_cancelled_ctr_q;
    assign pred_train_ctr_o       = pred_train_ctr_q;
    assign prev_drop_ctr_o        = prev_drop_ctr_q;

    always_comb begin : dbg_flat_comb
        mshr_state_flat_o          = 16'd0;
        mshr_issued_vec_o          = 8'd0;
        mshr_waiter_any_vec_o      = 8'd0;
        mshr_is_preview_vec_o      = 8'd0;
        mshr_demand_promoted_vec_o = 8'd0;
        for (int unsigned m = 0; m < MSHR_N; m++) begin
            mshr_state_flat_o[m*2 +: 2]   = m_state_q[m];
            mshr_issued_vec_o[m]          = m_issued_q[m];
            mshr_waiter_any_vec_o[m]      = (w_valid_q[m] != 4'b0000);
            mshr_is_preview_vec_o[m]      = m_is_preview_q[m];
            mshr_demand_promoted_vec_o[m] = m_demand_promoted_q[m];
        end
    end

endmodule

`default_nettype wire
