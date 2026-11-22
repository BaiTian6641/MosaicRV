// SPDX-License-Identifier: Apache-2.0
// MosaicRV — EF-02 + EF-03: L-path / T-path Classifier & Data-Centric Placement.
//
// Classifies each dispatched uop into `path_class_o` (0 = L_PATH, 1 = T_PATH) and
// `dst_cluster_o` (0..NUM_CLUSTERS-1) using:
//   1. Hard unbypassable filter FIRST:
//      `elig_mask = capability_mask_i & owner_mask_i & credit_avail_mask_i`,
//      `legal_o = |elig_mask`.
//   2. Producer provenance table indexed by `prf_tag` storing
//      `{valid, prf_gen, prod_cluster, durable}`, updated on `wb_valid_i` and
//      invalidated on `reuse_i`, `flush_i`, or `prf_gen` mismatch.
//   3. Bounded 2-bit saturating criticality predictor (0..3) indexed by PC,
//      trained via `train_valid_i`/`train_pc_i`/`train_stalled_i`, reset on
//      `ctx_change_i`.
//   4. Deterministic integer score combining producer locality, soft
//      memory-preview hint (`mem_hint_valid_i && mem_hint_ttl_i != 0`), cluster
//      occupancy, and criticality, with lowest-index deterministic tie-break.
//   5. Mandatory fairness (`age_escape`): `uop_age_i >= AGE_ESCAPE_MAX` or
//      consecutive L-path grants reaching `AGE_ESCAPE_MAX` reserves at least
//      `T_MIN_RESERVE` T_PATH dispatches so a `critical=3` flood never starves
//      T_PATH.

`default_nettype none
`resetall

module mosaic_lt_classifier #(
    parameter int unsigned NUM_CLUSTERS     = 4,
    parameter int unsigned PRF_ENTRIES      = 64,
    parameter int unsigned PRF_GEN_W        = 8,
    parameter int unsigned AGE_W            = 16,
    parameter int unsigned AGE_ESCAPE_MAX   = 8,
    parameter int unsigned T_MIN_RESERVE    = 2,
    parameter int unsigned CRIT_TBL_ENTRIES = 64,
    parameter int unsigned OCC_W            = 4,
    parameter int unsigned TTL_W            = 4,
    localparam int unsigned PRF_TAG_W       = (PRF_ENTRIES <= 1) ? 1 : $clog2(PRF_ENTRIES),
    localparam int unsigned CLUS_W          = (NUM_CLUSTERS <= 1) ? 1 : $clog2(NUM_CLUSTERS),
    localparam int unsigned CRIT_IDX_W      = (CRIT_TBL_ENTRIES <= 1) ? 1 : $clog2(CRIT_TBL_ENTRIES)
) (
    input  logic                              clk,
    input  logic                              rst_n,

    // Context & flush controls
    input  logic                              flush_i,
    input  logic                              ctx_change_i,

    // Dispatch request
    input  logic                              req_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                       req_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                              req_is_vec_i,
    input  logic                              req_is_long_lat_i,
    input  logic                              req_is_mem_i,
    input  logic                              req_rs1_valid_i,
    input  logic [PRF_TAG_W-1:0]              req_rs1_tag_i,
    input  logic [PRF_GEN_W-1:0]              req_rs1_gen_i,
    input  logic                              req_rs2_valid_i,
    input  logic [PRF_TAG_W-1:0]              req_rs2_tag_i,
    input  logic [PRF_GEN_W-1:0]              req_rs2_gen_i,
    input  logic [AGE_W-1:0]                  uop_age_i,

    // Hard eligibility & cluster status
    input  logic [NUM_CLUSTERS-1:0]           capability_mask_i,
    input  logic [NUM_CLUSTERS-1:0]           owner_mask_i,
    input  logic [NUM_CLUSTERS-1:0]           credit_avail_mask_i,
    input  logic [NUM_CLUSTERS-1:0]           cluster_is_t_mask_i,
    input  logic [NUM_CLUSTERS*OCC_W-1:0]     cluster_occ_i,

    // Soft memory-preview target-tile hint (advisory only)
    input  logic                              mem_hint_valid_i,
    input  logic [CLUS_W-1:0]                 mem_hint_cluster_i,
    input  logic [TTL_W-1:0]                  mem_hint_ttl_i,

    // Producer provenance update & tag reuse invalidation
    input  logic                              wb_valid_i,
    input  logic [PRF_TAG_W-1:0]              wb_tag_i,
    input  logic [PRF_GEN_W-1:0]              wb_gen_i,
    input  logic [CLUS_W-1:0]                 wb_cluster_i,
    input  logic                              wb_durable_i,
    input  logic                              reuse_i,
    input  logic [PRF_TAG_W-1:0]              reuse_tag_i,

    // Criticality predictor training feedback
    input  logic                              train_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                       train_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                              train_stalled_i,

    // Classification outputs
    output logic                              legal_o,
    output logic [NUM_CLUSTERS-1:0]           elig_mask_o,
    output logic                              path_class_o,
    output logic [CLUS_W-1:0]                 dst_cluster_o,
    output logic [1:0]                        criticality_o,
    output logic                              age_escape_o,
    output logic                              rs1_prov_hit_o,
    output logic                              rs2_prov_hit_o,
    output logic [15:0]                       best_score_o,

    // Telemetry counters
    output logic [31:0]                       o_l_grant_ctr_o,
    output logic [31:0]                       o_t_grant_ctr_o,
    output logic [31:0]                       o_illegal_ctr_o,
    output logic [31:0]                       o_escape_ctr_o,
    output logic [31:0]                       o_prov_stale_rej_ctr_o
);

    localparam logic        PATH_L       = 1'b0;
    localparam logic        PATH_T       = 1'b1;
    localparam logic [15:0] SCORE_BASE   = 16'd256;
    localparam logic [15:0] BONUS_DUR    = 16'd20;
    localparam logic [15:0] BONUS_SPEC   = 16'd14;
    localparam logic [15:0] BONUS_HINT   = 16'd12;
    localparam logic [15:0] BONUS_T_NAT  = 16'd16;
    localparam logic [15:0] BONUS_T_ESC  = 16'd128;
    localparam logic [15:0] BONUS_L_C2   = 16'd16;
    localparam logic [15:0] BONUS_L_C3   = 16'd24;

    // --------------------------------------------------------- state arrays
    logic [PRF_ENTRIES-1:0]      prov_valid_q;
    logic [PRF_GEN_W-1:0]        prov_gen_q     [0:PRF_ENTRIES-1];
    logic [CLUS_W-1:0]           prov_cluster_q [0:PRF_ENTRIES-1];
    logic [PRF_ENTRIES-1:0]      prov_durable_q;

    logic [1:0]                  crit_tbl_q     [0:CRIT_TBL_ENTRIES-1];

    logic [AGE_W-1:0]            consec_l_q;
    logic [15:0]                 t_reserve_rem_q;

    logic [31:0]                 l_grant_ctr_q;
    logic [31:0]                 t_grant_ctr_q;
    logic [31:0]                 illegal_ctr_q;
    logic [31:0]                 escape_ctr_q;
    logic [31:0]                 prov_stale_rej_ctr_q;

    // --------------------------------------------------- combinational wires
    logic [NUM_CLUSTERS-1:0]     elig_mask_c;
    logic                        legal_c;
    logic [CRIT_IDX_W-1:0]       req_crit_idx_c;
    logic [CRIT_IDX_W-1:0]       train_crit_idx_c;
    logic [1:0]                  criticality_c;

    logic                        rs1_prov_hit_c;
    logic                        rs2_prov_hit_c;
    logic                        rs1_prov_stale_c;
    logic                        rs2_prov_stale_c;
    logic                        mem_hint_ok_c;
    logic                        natural_t_c;
    logic                        age_escape_c;
    logic                        t_cluster_elig_c;
    logic                        has_t_domain_c;

    logic [CLUS_W-1:0]           best_cluster_c;
    logic [15:0]                 best_score_c;
    logic                        best_found_c;
    logic                        path_class_c;

    // --------------------------------------------------- hard filter & lookups
    always_comb begin : hard_filter_and_lookup
        elig_mask_c      = {NUM_CLUSTERS{1'b0}};
        legal_c          = 1'b0;
        req_crit_idx_c   = req_pc_i[CRIT_IDX_W+1:2];
        train_crit_idx_c = train_pc_i[CRIT_IDX_W+1:2];
        criticality_c    = crit_tbl_q[req_crit_idx_c];
        rs1_prov_hit_c   = 1'b0;
        rs2_prov_hit_c   = 1'b0;
        rs1_prov_stale_c = 1'b0;
        rs2_prov_stale_c = 1'b0;
        mem_hint_ok_c    = 1'b0;

`ifdef MOSAIC_LT_MUTANT_BYPASS_CAP
        // Mutant: ignores capability_mask_i in hard eligibility filter
        elig_mask_c = owner_mask_i & credit_avail_mask_i;
`else
        elig_mask_c = capability_mask_i & owner_mask_i & credit_avail_mask_i;
`endif
        legal_c = |elig_mask_c;

        rs1_prov_stale_c = req_rs1_valid_i && prov_valid_q[req_rs1_tag_i] &&
                           (prov_gen_q[req_rs1_tag_i] != req_rs1_gen_i);
        rs2_prov_stale_c = req_rs2_valid_i && prov_valid_q[req_rs2_tag_i] &&
                           (prov_gen_q[req_rs2_tag_i] != req_rs2_gen_i);

`ifdef MOSAIC_LT_MUTANT_STALE_PROV
        // Mutant: ignores prf_gen check on producer provenance lookup
        rs1_prov_hit_c = req_rs1_valid_i && prov_valid_q[req_rs1_tag_i];
        rs2_prov_hit_c = req_rs2_valid_i && prov_valid_q[req_rs2_tag_i];
`else
        rs1_prov_hit_c = req_rs1_valid_i && prov_valid_q[req_rs1_tag_i] &&
                         (prov_gen_q[req_rs1_tag_i] == req_rs1_gen_i);
        rs2_prov_hit_c = req_rs2_valid_i && prov_valid_q[req_rs2_tag_i] &&
                         (prov_gen_q[req_rs2_tag_i] == req_rs2_gen_i);
`endif

        mem_hint_ok_c = req_is_mem_i && mem_hint_valid_i &&
                        (mem_hint_ttl_i != {TTL_W{1'b0}});
    end

    // --------------------------------------------------- fairness & scoring
    always_comb begin : score_and_select
        natural_t_c      = 1'b0;
        age_escape_c     = 1'b0;
        has_t_domain_c   = 1'b0;
        t_cluster_elig_c = 1'b0;
        best_cluster_c   = {CLUS_W{1'b0}};
        best_score_c     = 16'd0;
        best_found_c     = 1'b0;
        path_class_c     = PATH_L;

        has_t_domain_c   = |cluster_is_t_mask_i;
        t_cluster_elig_c = |(elig_mask_c & cluster_is_t_mask_i);

        natural_t_c = req_is_vec_i ||
                      (req_is_long_lat_i && (criticality_c < 2'd3)) ||
                      (criticality_c <= 2'd1);

`ifdef MOSAIC_LT_MUTANT_NO_ESCAPE
        // Mutant: disables age escape and T_PATH service reserve
        age_escape_c = 1'b0;
`else
        age_escape_c = (uop_age_i >= AGE_W'(AGE_ESCAPE_MAX)) ||
                       ((T_MIN_RESERVE > 0) &&
                        ((consec_l_q >= AGE_W'(AGE_ESCAPE_MAX)) || (t_reserve_rem_q != 16'd0)));
`endif

        for (int unsigned c = 0; c < NUM_CLUSTERS; c = c + 1) begin
            logic [15:0] sc;
            logic [15:0] occ_pen;
            logic [OCC_W-1:0] occ_raw;
            sc      = SCORE_BASE;
            occ_raw = cluster_occ_i[c * OCC_W +: OCC_W];
            occ_pen = {{(15 - OCC_W){1'b0}}, occ_raw, 1'b0};

            if (rs1_prov_hit_c && (prov_cluster_q[req_rs1_tag_i] == CLUS_W'(c))) begin
                sc = sc + (prov_durable_q[req_rs1_tag_i] ? BONUS_DUR : BONUS_SPEC);
            end
            if (rs2_prov_hit_c && (prov_cluster_q[req_rs2_tag_i] == CLUS_W'(c))) begin
                sc = sc + (prov_durable_q[req_rs2_tag_i] ? BONUS_DUR : BONUS_SPEC);
            end

            if (mem_hint_ok_c && (mem_hint_cluster_i == CLUS_W'(c))) begin
                sc = sc + BONUS_HINT;
            end

            if (age_escape_c) begin
                if (cluster_is_t_mask_i[c]) begin
                    sc = sc + BONUS_T_ESC;
                end
            end else if (natural_t_c) begin
                if (cluster_is_t_mask_i[c]) begin
                    sc = sc + BONUS_T_NAT;
                end
            end else begin
                if (!cluster_is_t_mask_i[c]) begin
                    sc = sc + ((criticality_c == 2'd3) ? BONUS_L_C3 : BONUS_L_C2);
                end
            end

            sc = sc - occ_pen;

            if (elig_mask_c[c]) begin
                if (!best_found_c || (sc > best_score_c)) begin
                    best_found_c   = 1'b1;
                    best_score_c   = sc;
                    best_cluster_c = CLUS_W'(c);
                end
            end
        end

        if (!legal_c) begin
            path_class_c = PATH_L;
        end else if (has_t_domain_c) begin
            path_class_c = cluster_is_t_mask_i[best_cluster_c];
        end else begin
            path_class_c = (natural_t_c || age_escape_c) ? PATH_T : PATH_L;
        end
    end

    // -------------------------------------------------------- outputs
    assign legal_o                = legal_c;
    assign elig_mask_o            = elig_mask_c;
    assign path_class_o           = path_class_c;
    assign dst_cluster_o          = best_cluster_c;
    assign criticality_o          = criticality_c;
    assign age_escape_o           = legal_c && age_escape_c;
    assign rs1_prov_hit_o         = rs1_prov_hit_c;
    assign rs2_prov_hit_o         = rs2_prov_hit_c;
    assign best_score_o           = best_score_c;

    assign o_l_grant_ctr_o        = l_grant_ctr_q;
    assign o_t_grant_ctr_o        = t_grant_ctr_q;
    assign o_illegal_ctr_o        = illegal_ctr_q;
    assign o_escape_ctr_o         = escape_ctr_q;
    assign o_prov_stale_rej_ctr_o = prov_stale_rej_ctr_q;

    // --------------------------------------------------- sequential state
    always_ff @(posedge clk) begin : state_update
        if (!rst_n) begin
            prov_valid_q         <= {PRF_ENTRIES{1'b0}};
            prov_durable_q       <= {PRF_ENTRIES{1'b0}};
            consec_l_q           <= {AGE_W{1'b0}};
            t_reserve_rem_q      <= 16'd0;
            l_grant_ctr_q        <= 32'd0;
            t_grant_ctr_q        <= 32'd0;
            illegal_ctr_q        <= 32'd0;
            escape_ctr_q         <= 32'd0;
            prov_stale_rej_ctr_q <= 32'd0;

            for (int unsigned i = 0; i < PRF_ENTRIES; i = i + 1) begin
                prov_gen_q[i]     <= {PRF_GEN_W{1'b0}};
                prov_cluster_q[i] <= {CLUS_W{1'b0}};
            end
            for (int unsigned i = 0; i < CRIT_TBL_ENTRIES; i = i + 1) begin
                crit_tbl_q[i] <= 2'd0;
            end
        end else begin
            // 1. Provenance updates & invalidations
            if (flush_i) begin
                prov_valid_q   <= {PRF_ENTRIES{1'b0}};
                prov_durable_q <= {PRF_ENTRIES{1'b0}};
            end else begin
                if (wb_valid_i && !(reuse_i && (reuse_tag_i == wb_tag_i))) begin
                    prov_valid_q[wb_tag_i]   <= 1'b1;
                    prov_gen_q[wb_tag_i]     <= wb_gen_i;
                    prov_cluster_q[wb_tag_i] <= wb_cluster_i;
                    prov_durable_q[wb_tag_i] <= wb_durable_i;
                end
                if (reuse_i) begin
                    prov_valid_q[reuse_tag_i]   <= 1'b0;
                    prov_durable_q[reuse_tag_i] <= 1'b0;
                end
            end

            // 2. Criticality predictor training / context reset
            if (ctx_change_i) begin
                for (int unsigned i = 0; i < CRIT_TBL_ENTRIES; i = i + 1) begin
                    crit_tbl_q[i] <= 2'd0;
                end
            end else if (train_valid_i) begin
                if (train_stalled_i) begin
                    if (crit_tbl_q[train_crit_idx_c] != 2'd3) begin
                        crit_tbl_q[train_crit_idx_c] <= crit_tbl_q[train_crit_idx_c] + 2'd1;
                    end
                end else begin
                    if (crit_tbl_q[train_crit_idx_c] != 2'd0) begin
                        crit_tbl_q[train_crit_idx_c] <= crit_tbl_q[train_crit_idx_c] - 2'd1;
                    end
                end
            end

            // 3. Fairness / T_MIN_RESERVE & telemetry counters
            if (flush_i) begin
                consec_l_q      <= {AGE_W{1'b0}};
                t_reserve_rem_q <= 16'd0;
            end else if (req_valid_i) begin
                if (!legal_c) begin
                    illegal_ctr_q <= illegal_ctr_q + 32'd1;
                end else begin
                    if (age_escape_c) begin
                        escape_ctr_q <= escape_ctr_q + 32'd1;
                    end

                    if (path_class_c == PATH_T) begin
                        t_grant_ctr_q <= t_grant_ctr_q + 32'd1;
                        consec_l_q    <= {AGE_W{1'b0}};
                        if (t_reserve_rem_q != 16'd0) begin
                            t_reserve_rem_q <= t_reserve_rem_q - 16'd1;
                        end else if ((consec_l_q >= AGE_W'(AGE_ESCAPE_MAX)) &&
                                     (T_MIN_RESERVE > 1)) begin
                            t_reserve_rem_q <= 16'(T_MIN_RESERVE - 1);
                        end
                    end else begin
                        l_grant_ctr_q <= l_grant_ctr_q + 32'd1;
                        if (t_cluster_elig_c || !has_t_domain_c) begin
                            if (consec_l_q < AGE_W'(AGE_ESCAPE_MAX)) begin
                                consec_l_q <= consec_l_q + {{(AGE_W-1){1'b0}}, 1'b1};
                            end
                        end
                    end
                end

                if (rs1_prov_stale_c || rs2_prov_stale_c) begin
                    prov_stale_rej_ctr_q <= prov_stale_rej_ctr_q +
                                            {30'd0, ({1'b0, rs1_prov_stale_c} + {1'b0, rs2_prov_stale_c})};
                end
            end
        end
    end

endmodule : mosaic_lt_classifier

`resetall
`default_nettype wire
