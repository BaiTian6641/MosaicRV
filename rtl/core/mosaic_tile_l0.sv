// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-04 + MP-06: Clean-only Tile-L0 Sector Buffer.
//
// Properties enforced:
//   * Geometry: SETS=16, WAYS=2, 64B line = 4 x 16B sectors (8 x 64-bit words).
//   * Clean-only & confidence-tiered install: installs ONLY when
//       fill_valid_i && fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
//       (fill_sector_mask_i != 4'b0000) && !same_cycle_inv_fill.
//   * Same-cycle invalidation precedence: any invalidation (inv_store_i,
//     inv_amo_i, inv_snoop_i, inv_cmo_i, inv_context_i, inv_all_i) overrides
//     BOTH same-cycle lookup hit (forces miss/fallback) AND same-cycle fill
//     install.
//   * Exact lookup match on:
//       {valid, pa_line, sector_valid, line_inst_gen, line_ver, perm_gen,
//        asid, owner_gen}.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_L0_MUTANT_IGNORE_INV
//   - MOSAIC_L0_MUTANT_STALE_VER
//   - MOSAIC_L0_MUTANT_NO_SCRUB
//   - MOSAIC_L0_MUTANT_SPEC_EVICT_COMMITTED
//   - MOSAIC_L0_MUTANT_IGNORE_PIN
//   - MOSAIC_L0_MUTANT_CROSS_PRIV_HIT

`default_nettype none

module mosaic_tile_l0 (
    input  logic         clk_i,
    input  logic         rst_i,

    // Addressing mode: 0 = line-set (pa[9:6]), 1 = strict 1-line-per-4KiB-page (pa[15:12])
    input  logic         page_mode_i            = 1'b0,

    // Lookup port
    input  logic         req_valid_i,
    input  logic [63:0]  req_pa_i,
    input  logic [1:0]   req_size_i,           // 0=1B, 1=2B, 2=4B, 3=8B
    input  logic [15:0]  req_line_inst_gen_i,
    input  logic [15:0]  req_line_ver_i,
    input  logic [15:0]  req_perm_gen_i,
    input  logic [15:0]  req_asid_i,
    input  logic [15:0]  req_owner_gen_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]   req_hart_id_i          = 2'd0,
    input  logic [1:0]   req_priv_i             = 2'd0,
    input  logic         req_virt_i             = 1'b0,
    input  logic [13:0]  req_vmid_i             = 14'd0,
    input  logic         req_pin_i              = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         req_hit_o,
    output logic         req_fallback_o,
    output logic [63:0]  req_data_o,
    output logic         req_hit_way_o,

    // Confidence-tiered clean fill port
    input  logic         fill_valid_i,
    input  logic         fill_clean_ok_i,
    input  logic [1:0]   fill_conf_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  fill_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [3:0]   fill_sector_mask_i,
    input  logic [511:0] fill_data_i,
    input  logic [15:0]  fill_line_inst_gen_i,
    input  logic [15:0]  fill_line_ver_i,
    input  logic [15:0]  fill_perm_gen_i,
    input  logic [15:0]  fill_asid_i,
    input  logic [15:0]  fill_owner_gen_i,
    input  logic [1:0]   fill_hart_id_i         = 2'd0,
    input  logic [1:0]   fill_priv_i            = 2'd0,
    input  logic         fill_virt_i            = 1'b0,
    input  logic [13:0]  fill_vmid_i            = 14'd0,
    input  logic         fill_spec_i            = 1'b0,
    output logic         fill_installed_o,
    output logic         fill_rejected_o,
    output logic         evict_valid_o,
    output logic [57:0]  evict_pa_line_o,
    output logic [15:0]  evict_inst_gen_o,
    output logic [51:0]  evict_ppn_o,
    output logic         evict_refused_o,

    // Invalidation & speculative squash sources (all take precedence over same-cycle hit & fill)
    input  logic         inv_store_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  inv_store_pa_i,
    input  logic         inv_amo_i,
    input  logic [63:0]  inv_amo_pa_i,
    input  logic         inv_snoop_i,
    input  logic [63:0]  inv_snoop_pa_i,
    input  logic         inv_cmo_i,
    input  logic [63:0]  inv_cmo_pa_i,
    input  logic         inv_l1_evict_i         = 1'b0,
    input  logic [63:0]  inv_l1_evict_pa_i      = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         inv_page_i             = 1'b0,
    input  logic [51:0]  inv_page_ppn_i         = 52'd0,
    input  logic         inv_context_i,
    input  logic         inv_context_by_asid_i,
    input  logic [15:0]  inv_context_asid_i,
    input  logic         inv_all_i,
    input  logic         spec_squash_i          = 1'b0,

    // Debug & telemetry
    input  logic [3:0]   dbg_set_i,
    input  logic         dbg_way_i,
    output logic         dbg_valid_o,
    output logic [57:0]  dbg_pa_line_o,
    output logic [3:0]   dbg_sector_valid_o,
    output logic [15:0]  dbg_line_inst_gen_o,
    output logic [15:0]  dbg_line_ver_o,
    output logic [63:0]  dbg_data_w0_o,
    output logic         dbg_spec_o,
    output logic [31:0]  hit_ctr_o,
    output logic [31:0]  miss_ctr_o,
    output logic [31:0]  fill_ctr_o,
    output logic [31:0]  fill_refused_ctr_o,
    output logic [31:0]  inv_ctr_o,
    output logic [31:0]  race_refuse_ctr_o,
    output logic [31:0]  scrub_ctr_o,
    output logic [31:0]  evict_refused_ctr_o
);

    localparam int unsigned SETS           = 16;
    localparam int unsigned WAYS           = 2;
    localparam int unsigned LINES          = SETS * WAYS;
    localparam int unsigned WORDS_PER_LINE = 8;

`ifdef MOSAIC_L0_MUTANT_IGNORE_INV
    localparam logic MUT_IGNORE_INV = 1'b1;
`else
    localparam logic MUT_IGNORE_INV = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_STALE_VER
    localparam logic MUT_STALE_VER = 1'b1;
`else
    localparam logic MUT_STALE_VER = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_NO_SCRUB
    localparam logic MUT_NO_SCRUB = 1'b1;
`else
    localparam logic MUT_NO_SCRUB = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_SPEC_EVICT_COMMITTED
    localparam logic MUT_SPEC_EVICT_COMMITTED = 1'b1;
`else
    localparam logic MUT_SPEC_EVICT_COMMITTED = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_IGNORE_PIN
    localparam logic MUT_IGNORE_PIN = 1'b1;
`else
    localparam logic MUT_IGNORE_PIN = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_CROSS_PRIV_HIT
    localparam logic MUT_CROSS_PRIV_HIT = 1'b1;
`else
    localparam logic MUT_CROSS_PRIV_HIT = 1'b0;
`endif

    // Metadata arrays indexed by {set[3:0], way[0]} (0..31)
    logic [LINES-1:0] valid_q;
    logic [57:0]      pa_line_q       [0:LINES-1];
    logic [3:0]       sector_valid_q  [0:LINES-1];
    logic [15:0]      line_inst_gen_q [0:LINES-1];
    logic [15:0]      line_ver_q      [0:LINES-1];
    logic [15:0]      perm_gen_q      [0:LINES-1];
    logic [15:0]      asid_q          [0:LINES-1];
    logic [15:0]      owner_gen_q     [0:LINES-1];
    logic [1:0]       hart_id_q       [0:LINES-1];
    logic [1:0]       priv_q          [0:LINES-1];
    logic [LINES-1:0] virt_q;
    logic [13:0]      vmid_q          [0:LINES-1];
    logic [LINES-1:0] spec_q;
    logic [SETS-1:0]  plru_q;

    // 64-bit word data array: index = {line_idx[4:0], word_idx[2:0]} (256 x 64-bit words)
    logic [63:0] data_mem_q [0:LINES*WORDS_PER_LINE-1];

    // Counters
    logic [31:0] hit_ctr_q;
    logic [31:0] miss_ctr_q;
    logic [31:0] fill_ctr_q;
    logic [31:0] fill_refused_ctr_q;
    logic [31:0] inv_ctr_q;
    logic [31:0] race_refuse_ctr_q;
    logic [31:0] scrub_ctr_q;
    logic [31:0] evict_refused_ctr_q;

    // Derived line, page, & set identities
    logic [57:0] req_pa_line_c, fill_pa_line_c;
    logic [51:0] req_ppn_c, fill_ppn_c;
    logic [57:0] store_line_c, amo_line_c, snoop_line_c, cmo_line_c, l1_evict_line_c;
    logic [3:0]  req_set_c, fill_set_c;

    assign req_pa_line_c   = req_pa_i[63:6];
    assign fill_pa_line_c  = fill_pa_i[63:6];
    assign req_ppn_c       = req_pa_i[63:12];
    assign fill_ppn_c      = fill_pa_i[63:12];
    assign store_line_c    = inv_store_pa_i[63:6];
    assign amo_line_c      = inv_amo_pa_i[63:6];
    assign snoop_line_c    = inv_snoop_pa_i[63:6];
    assign cmo_line_c      = inv_cmo_pa_i[63:6];
    assign l1_evict_line_c = inv_l1_evict_pa_i[63:6];
    assign req_set_c       = page_mode_i ? req_pa_i[15:12]  : req_pa_i[9:6];
    assign fill_set_c      = page_mode_i ? fill_pa_i[15:12] : fill_pa_i[9:6];

    // Request sector mask & line-crossing check
    logic [6:0] req_byte_len_c;
    logic       req_cross_64b_c;
    logic [3:0] req_sec_mask_c;

    always_comb begin : req_sector_comb
        logic [1:0] sec0;
        req_byte_len_c  = 7'd1;
        req_cross_64b_c = 1'b0;
        req_sec_mask_c  = 4'b0000;
        sec0            = req_pa_i[5:4];

        case (req_size_i)
            2'd0:    req_byte_len_c = 7'd1;
            2'd1:    req_byte_len_c = 7'd2;
            2'd2:    req_byte_len_c = 7'd4;
            default: req_byte_len_c = 7'd8;
        endcase
        req_cross_64b_c = (({1'b0, req_pa_i[5:0]} + req_byte_len_c) > 7'd64);
        req_sec_mask_c[sec0] = 1'b1;
        if ((({1'b0, req_pa_i[3:0]} + req_byte_len_c[4:0]) > 5'd16) && (sec0 != 2'd3)) begin
            req_sec_mask_c[sec0 + 2'd1] = 1'b1;
        end
    end

    // Same-cycle invalidation masks per entry + lookup/fill override checks
    // Split into independent combinational blocks so fill_* signals never feed inv_any_req_c.
    logic [LINES-1:0] inv_entry_mask_c;
    logic             inv_any_req_c;
    logic             inv_any_fill_c;
    logic             eff_inv_store_c, eff_inv_snoop_c;

    assign eff_inv_store_c = !MUT_IGNORE_INV && inv_store_i;
    assign eff_inv_snoop_c = !MUT_IGNORE_INV && inv_snoop_i;

    assign inv_any_req_c = inv_all_i ||
                           (inv_context_i  && (!inv_context_by_asid_i || (req_asid_i == inv_context_asid_i))) ||
                           (inv_page_i     && (req_ppn_c == inv_page_ppn_i)) ||
                           (eff_inv_store_c && (store_line_c    == req_pa_line_c)) ||
                           (inv_amo_i       && (amo_line_c      == req_pa_line_c)) ||
                           (eff_inv_snoop_c && (snoop_line_c    == req_pa_line_c)) ||
                           (inv_cmo_i       && (cmo_line_c      == req_pa_line_c)) ||
                           (inv_l1_evict_i  && (l1_evict_line_c == req_pa_line_c));

    assign inv_any_fill_c = inv_all_i ||
                            (inv_context_i  && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
                            (inv_page_i     && (fill_ppn_c == inv_page_ppn_i)) ||
                            (eff_inv_store_c && (store_line_c    == fill_pa_line_c)) ||
                            (inv_amo_i       && (amo_line_c      == fill_pa_line_c)) ||
                            (eff_inv_snoop_c && (snoop_line_c    == fill_pa_line_c)) ||
                            (inv_cmo_i       && (cmo_line_c      == fill_pa_line_c)) ||
                            (inv_l1_evict_i  && (l1_evict_line_c == fill_pa_line_c)) ||
                            (spec_squash_i   && fill_spec_i);

    always_comb begin : inv_mask_comb
        inv_entry_mask_c = {LINES{1'b0}};
        for (int unsigned idx = 0; idx < LINES; idx++) begin
            if (valid_q[idx]) begin
                if (inv_all_i ||
                    (inv_context_i  && (!inv_context_by_asid_i || (asid_q[idx] == inv_context_asid_i))) ||
                    (inv_page_i     && (pa_line_q[idx][57:6] == inv_page_ppn_i)) ||
                    (eff_inv_store_c && (pa_line_q[idx] == store_line_c))    ||
                    (inv_amo_i       && (pa_line_q[idx] == amo_line_c))      ||
                    (eff_inv_snoop_c && (pa_line_q[idx] == snoop_line_c))    ||
                    (inv_cmo_i       && (pa_line_q[idx] == cmo_line_c))      ||
                    (inv_l1_evict_i  && (pa_line_q[idx] == l1_evict_line_c)) ||
                    (spec_squash_i   && spec_q[idx])) begin
                    inv_entry_mask_c[idx] = 1'b1;
                end
            end
        end
    end

    // Lookup hit & data read
    logic [4:0]  req_idx0_c, req_idx1_c;
    logic        tag_match0_c, tag_match1_c;
    logic        way_match0_c, way_match1_c;
    logic        raw_hit_c;
    logic        hit_way_c;
    logic [4:0]  hit_idx_c;
    logic [63:0] hit_data_c;

    assign req_idx0_c = {req_set_c, 1'b0};
    assign req_idx1_c = {req_set_c, 1'b1};

    always_comb begin : lookup_comb
        logic       ver_ok0, ver_ok1;
        logic       dom_ok0, dom_ok1;
        logic [2:0] w0, w1;
        logic [127:0] two_words;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0] shifted_words;
        /* verilator lint_on UNUSEDSIGNAL */

        if (MUT_STALE_VER) begin
            ver_ok0 = 1'b1;
            ver_ok1 = 1'b1;
        end else begin
            ver_ok0 = (line_inst_gen_q[req_idx0_c] == req_line_inst_gen_i) &&
                      (line_ver_q[req_idx0_c]      == req_line_ver_i);
            ver_ok1 = (line_inst_gen_q[req_idx1_c] == req_line_inst_gen_i) &&
                      (line_ver_q[req_idx1_c]      == req_line_ver_i);
        end

        if (MUT_CROSS_PRIV_HIT) begin
            dom_ok0 = 1'b1;
            dom_ok1 = 1'b1;
        end else begin
            dom_ok0 = (hart_id_q[req_idx0_c] == req_hart_id_i) &&
                      (priv_q[req_idx0_c]    == req_priv_i)    &&
                      (virt_q[req_idx0_c]    == req_virt_i)    &&
                      (vmid_q[req_idx0_c]    == req_vmid_i);
            dom_ok1 = (hart_id_q[req_idx1_c] == req_hart_id_i) &&
                      (priv_q[req_idx1_c]    == req_priv_i)    &&
                      (virt_q[req_idx1_c]    == req_virt_i)    &&
                      (vmid_q[req_idx1_c]    == req_vmid_i);
        end

        tag_match0_c = valid_q[req_idx0_c] &&
                       (pa_line_q[req_idx0_c] == req_pa_line_c) &&
                       ((sector_valid_q[req_idx0_c] & req_sec_mask_c) == req_sec_mask_c) &&
                       ver_ok0 && dom_ok0 &&
                       (perm_gen_q[req_idx0_c]  == req_perm_gen_i) &&
                       (asid_q[req_idx0_c]      == req_asid_i) &&
                       (owner_gen_q[req_idx0_c] == req_owner_gen_i);

        tag_match1_c = valid_q[req_idx1_c] &&
                       (pa_line_q[req_idx1_c] == req_pa_line_c) &&
                       ((sector_valid_q[req_idx1_c] & req_sec_mask_c) == req_sec_mask_c) &&
                       ver_ok1 && dom_ok1 &&
                       (perm_gen_q[req_idx1_c]  == req_perm_gen_i) &&
                       (asid_q[req_idx1_c]      == req_asid_i) &&
                       (owner_gen_q[req_idx1_c] == req_owner_gen_i);

        way_match0_c = tag_match0_c && !req_cross_64b_c;
        way_match1_c = tag_match1_c && !req_cross_64b_c;
        raw_hit_c    = way_match0_c || way_match1_c;
        hit_way_c    = way_match0_c ? 1'b0 : 1'b1;
        hit_idx_c    = {req_set_c, hit_way_c};

        w0 = req_pa_i[5:3];
        w1 = (w0 == 3'd7) ? 3'd7 : (w0 + 3'd1);
        two_words     = {data_mem_q[{hit_idx_c, w1}], data_mem_q[{hit_idx_c, w0}]};
        shifted_words = two_words >> {req_pa_i[2:0], 3'b000};
        case (req_size_i)
            2'd0:    hit_data_c = {56'd0, shifted_words[7:0]};
            2'd1:    hit_data_c = {48'd0, shifted_words[15:0]};
            2'd2:    hit_data_c = {32'd0, shifted_words[31:0]};
            default: hit_data_c = shifted_words[63:0];
        endcase
    end

    logic req_inv_blocked_c;
    assign req_inv_blocked_c = inv_any_req_c || inv_entry_mask_c[hit_idx_c];
    assign req_hit_o         = req_valid_i && raw_hit_c && !req_inv_blocked_c;
    assign req_fallback_o    = req_valid_i && !req_hit_o;
    assign req_data_o        = req_hit_o ? hit_data_c : 64'd0;
    assign req_hit_way_o     = hit_way_c;

    // Fill victim selection, line-per-page replacement, & eviction-security gating
    logic [4:0] fill_idx0_c, fill_idx1_c;
    logic       fill_dom_match0_c, fill_dom_match1_c;
    logic       fill_merge0_raw_c, fill_merge1_raw_c;
    logic       fill_merge0_c, fill_merge1_c;
    logic       fill_spec_conflict_c;
    logic       same_page_dom0_c, same_page_dom1_c;
    logic       way_free0_c, way_free1_c;
    logic       way_pinned0_c, way_pinned1_c;
    logic       way_spec_blocked0_c, way_spec_blocked1_c;
    logic       way_evictable0_c, way_evictable1_c;
    logic       fill_way_c;
    logic [4:0] fill_target_idx_c;
    logic       fill_base_ok_c;
    logic       fill_refuse_evict_c;
    logic       fill_ok_c;
    logic       fill_evicts_c;

    assign fill_idx0_c = {fill_set_c, 1'b0};
    assign fill_idx1_c = {fill_set_c, 1'b1};

    always_comb begin : fill_decide_comb
        logic plru_v, alt_v;

        fill_base_ok_c = fill_valid_i && fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
                         (fill_sector_mask_i != 4'b0000) && !inv_any_fill_c;

        fill_dom_match0_c = (hart_id_q[fill_idx0_c] == fill_hart_id_i) &&
                            (priv_q[fill_idx0_c]    == fill_priv_i)    &&
                            (virt_q[fill_idx0_c]    == fill_virt_i)    &&
                            (vmid_q[fill_idx0_c]    == fill_vmid_i)    &&
                            (perm_gen_q[fill_idx0_c] == fill_perm_gen_i) &&
                            (asid_q[fill_idx0_c]    == fill_asid_i)    &&
                            (owner_gen_q[fill_idx0_c] == fill_owner_gen_i);

        fill_dom_match1_c = (hart_id_q[fill_idx1_c] == fill_hart_id_i) &&
                            (priv_q[fill_idx1_c]    == fill_priv_i)    &&
                            (virt_q[fill_idx1_c]    == fill_virt_i)    &&
                            (vmid_q[fill_idx1_c]    == fill_vmid_i)    &&
                            (perm_gen_q[fill_idx1_c] == fill_perm_gen_i) &&
                            (asid_q[fill_idx1_c]    == fill_asid_i)    &&
                            (owner_gen_q[fill_idx1_c] == fill_owner_gen_i);

        fill_merge0_raw_c = valid_q[fill_idx0_c] && !inv_entry_mask_c[fill_idx0_c] &&
                            (pa_line_q[fill_idx0_c]       == fill_pa_line_c) &&
                            (line_inst_gen_q[fill_idx0_c] == fill_line_inst_gen_i) &&
                            (line_ver_q[fill_idx0_c]      == fill_line_ver_i) &&
                            fill_dom_match0_c;

        fill_merge1_raw_c = valid_q[fill_idx1_c] && !inv_entry_mask_c[fill_idx1_c] &&
                            (pa_line_q[fill_idx1_c]       == fill_pa_line_c) &&
                            (line_inst_gen_q[fill_idx1_c] == fill_line_inst_gen_i) &&
                            (line_ver_q[fill_idx1_c]      == fill_line_ver_i) &&
                            fill_dom_match1_c;

        // Speculative fills cannot modify committed entries even for sector merges
        fill_spec_conflict_c = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i &&
                               ((fill_merge0_raw_c && !spec_q[fill_idx0_c]) ||
                                (fill_merge1_raw_c && !spec_q[fill_idx1_c]));

        fill_merge0_c = fill_merge0_raw_c &&
                        (!fill_spec_i || spec_q[fill_idx0_c] || MUT_SPEC_EVICT_COMMITTED);
        fill_merge1_c = fill_merge1_raw_c &&
                        (!fill_spec_i || spec_q[fill_idx1_c] || MUT_SPEC_EVICT_COMMITTED);

        same_page_dom0_c = page_mode_i && valid_q[fill_idx0_c] && !inv_entry_mask_c[fill_idx0_c] &&
                           (pa_line_q[fill_idx0_c][57:6] == fill_ppn_c) && fill_dom_match0_c;
        same_page_dom1_c = page_mode_i && valid_q[fill_idx1_c] && !inv_entry_mask_c[fill_idx1_c] &&
                           (pa_line_q[fill_idx1_c][57:6] == fill_ppn_c) && fill_dom_match1_c;

        way_free0_c = !valid_q[fill_idx0_c] || inv_entry_mask_c[fill_idx0_c];
        way_free1_c = !valid_q[fill_idx1_c] || inv_entry_mask_c[fill_idx1_c];

        way_pinned0_c = !MUT_IGNORE_PIN && req_valid_i && req_pin_i && !inv_any_req_c &&
                        !inv_entry_mask_c[req_idx0_c] && way_match0_c && (req_set_c == fill_set_c);
        way_pinned1_c = !MUT_IGNORE_PIN && req_valid_i && req_pin_i && !inv_any_req_c &&
                        !inv_entry_mask_c[req_idx1_c] && way_match1_c && (req_set_c == fill_set_c);

        way_spec_blocked0_c = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i &&
                              valid_q[fill_idx0_c] && !inv_entry_mask_c[fill_idx0_c] && !spec_q[fill_idx0_c];
        way_spec_blocked1_c = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i &&
                              valid_q[fill_idx1_c] && !inv_entry_mask_c[fill_idx1_c] && !spec_q[fill_idx1_c];

        way_evictable0_c = way_free0_c || (!way_pinned0_c && !way_spec_blocked0_c);
        way_evictable1_c = way_free1_c || (!way_pinned1_c && !way_spec_blocked1_c);

        fill_refuse_evict_c = 1'b0;
        fill_way_c          = 1'b0;
        plru_v              = plru_q[fill_set_c];
        alt_v               = ~plru_v;

        if (fill_spec_conflict_c) begin
            fill_refuse_evict_c = 1'b1;
            fill_way_c          = fill_merge1_raw_c ? 1'b1 : 1'b0;
        end else if (fill_merge0_c) begin
            fill_way_c = 1'b0;
        end else if (fill_merge1_c) begin
            fill_way_c = 1'b1;
        end else if (same_page_dom0_c) begin
            fill_way_c = 1'b0;
            if (!way_evictable0_c) begin
                fill_refuse_evict_c = 1'b1;
            end
        end else if (same_page_dom1_c) begin
            fill_way_c = 1'b1;
            if (!way_evictable1_c) begin
                fill_refuse_evict_c = 1'b1;
            end
        end else if (way_free0_c) begin
            fill_way_c = 1'b0;
        end else if (way_free1_c) begin
            fill_way_c = 1'b1;
        end else begin
            if (!fill_spec_i && !spec_q[{fill_set_c, plru_v}] && spec_q[{fill_set_c, alt_v}] &&
                (alt_v ? way_evictable1_c : way_evictable0_c)) begin
                fill_way_c = alt_v;
            end else if (plru_v ? way_evictable1_c : way_evictable0_c) begin
                fill_way_c = plru_v;
            end else if (alt_v ? way_evictable1_c : way_evictable0_c) begin
                fill_way_c = alt_v;
            end else begin
                fill_way_c          = plru_v;
                fill_refuse_evict_c = 1'b1;
            end
        end

        fill_ok_c         = fill_base_ok_c && !fill_refuse_evict_c;
        fill_target_idx_c = {fill_set_c, fill_way_c};
        fill_evicts_c     = fill_ok_c && !(fill_merge0_c || fill_merge1_c) &&
                            valid_q[fill_target_idx_c] && !inv_entry_mask_c[fill_target_idx_c];
    end

    assign fill_installed_o = fill_ok_c;
    assign fill_rejected_o  = fill_valid_i && !fill_ok_c;
    assign evict_valid_o    = fill_evicts_c;
    assign evict_pa_line_o  = fill_evicts_c ? pa_line_q[fill_target_idx_c] : 58'd0;
    assign evict_inst_gen_o = fill_evicts_c ? line_inst_gen_q[fill_target_idx_c] : 16'd0;
    assign evict_ppn_o      = fill_evicts_c ? pa_line_q[fill_target_idx_c][57:6] : 52'd0;
    assign evict_refused_o  = fill_base_ok_c && fill_refuse_evict_c;

    always_ff @(posedge clk_i) begin : seq_state
        if (rst_i) begin
            valid_q             <= {LINES{1'b0}};
            virt_q              <= {LINES{1'b0}};
            spec_q              <= {LINES{1'b0}};
            plru_q              <= {SETS{1'b0}};
            hit_ctr_q           <= 32'd0;
            miss_ctr_q          <= 32'd0;
            fill_ctr_q          <= 32'd0;
            fill_refused_ctr_q  <= 32'd0;
            inv_ctr_q           <= 32'd0;
            race_refuse_ctr_q   <= 32'd0;
            scrub_ctr_q         <= 32'd0;
            evict_refused_ctr_q <= 32'd0;
            for (int unsigned idx = 0; idx < LINES; idx++) begin
                pa_line_q[idx]       <= 58'd0;
                sector_valid_q[idx]  <= 4'b0000;
                line_inst_gen_q[idx] <= 16'd0;
                line_ver_q[idx]      <= 16'd0;
                perm_gen_q[idx]      <= 16'd0;
                asid_q[idx]          <= 16'd0;
                owner_gen_q[idx]     <= 16'd0;
                hart_id_q[idx]       <= 2'd0;
                priv_q[idx]          <= 2'd0;
                vmid_q[idx]          <= 14'd0;
            end
            for (int unsigned k = 0; k < LINES * WORDS_PER_LINE; k++) begin
                data_mem_q[k] <= 64'd0;
            end
        end else begin
            // Invalidation & full zero-scrubbing take effect first
            for (int unsigned idx = 0; idx < LINES; idx++) begin
                if (inv_entry_mask_c[idx]) begin
                    valid_q[idx]        <= 1'b0;
                    sector_valid_q[idx] <= 4'b0000;
                    if (!MUT_NO_SCRUB) begin
                        pa_line_q[idx]       <= 58'd0;
                        line_inst_gen_q[idx] <= 16'd0;
                        line_ver_q[idx]      <= 16'd0;
                        perm_gen_q[idx]      <= 16'd0;
                        asid_q[idx]          <= 16'd0;
                        owner_gen_q[idx]     <= 16'd0;
                        hart_id_q[idx]       <= 2'd0;
                        priv_q[idx]          <= 2'd0;
                        virt_q[idx]          <= 1'b0;
                        vmid_q[idx]          <= 14'd0;
                        spec_q[idx]          <= 1'b0;
                        for (int unsigned w = 0; w < WORDS_PER_LINE; w++) begin
                            data_mem_q[{idx[4:0], w[2:0]}] <= 64'd0;
                        end
                    end
                end
            end

            // Update PLRU and promote non-speculative ROB-head lookup hit to committed
            if (req_hit_o) begin
                plru_q[req_set_c] <= ~hit_way_c;
                if (req_pin_i && !inv_entry_mask_c[{req_set_c, hit_way_c}] &&
                    !(fill_ok_c && (fill_target_idx_c == {req_set_c, hit_way_c}))) begin
                    spec_q[{req_set_c, hit_way_c}] <= 1'b0;
                end
            end

            // Fill install (blocked on any same-cycle invalidation, squash, or eviction refusal)
            if (fill_ok_c) begin
                valid_q[fill_target_idx_c]         <= 1'b1;
                pa_line_q[fill_target_idx_c]       <= fill_pa_line_c;
                line_inst_gen_q[fill_target_idx_c] <= fill_line_inst_gen_i;
                line_ver_q[fill_target_idx_c]      <= fill_line_ver_i;
                perm_gen_q[fill_target_idx_c]      <= fill_perm_gen_i;
                asid_q[fill_target_idx_c]          <= fill_asid_i;
                owner_gen_q[fill_target_idx_c]     <= fill_owner_gen_i;
                hart_id_q[fill_target_idx_c]       <= fill_hart_id_i;
                priv_q[fill_target_idx_c]          <= fill_priv_i;
                virt_q[fill_target_idx_c]          <= fill_virt_i;
                vmid_q[fill_target_idx_c]          <= fill_vmid_i;
                spec_q[fill_target_idx_c]          <= fill_spec_i;
                plru_q[fill_set_c]                 <= ~fill_way_c;

                if (fill_merge0_c || fill_merge1_c) begin
                    sector_valid_q[fill_target_idx_c] <= sector_valid_q[fill_target_idx_c] | fill_sector_mask_i;
                end else begin
                    sector_valid_q[fill_target_idx_c] <= fill_sector_mask_i;
                end

                for (int unsigned sec = 0; sec < 4; sec++) begin
                    logic [2:0] w_even, w_odd;
                    w_even = {sec[1:0], 1'b0};
                    w_odd  = {sec[1:0], 1'b1};
                    if (fill_sector_mask_i[sec]) begin
                        data_mem_q[{fill_target_idx_c, w_even}] <= fill_data_i[w_even * 64 +: 64];
                        data_mem_q[{fill_target_idx_c, w_odd}]  <= fill_data_i[w_odd  * 64 +: 64];
                    end else if (!(fill_merge0_c || fill_merge1_c) && !MUT_NO_SCRUB) begin
                        data_mem_q[{fill_target_idx_c, w_even}] <= 64'd0;
                        data_mem_q[{fill_target_idx_c, w_odd}]  <= 64'd0;
                    end
                end
            end

            // Telemetry counters
            if (req_valid_i) begin
                if (req_hit_o) begin
                    hit_ctr_q <= hit_ctr_q + 32'd1;
                end else begin
                    miss_ctr_q <= miss_ctr_q + 32'd1;
                    if (raw_hit_c && req_inv_blocked_c) begin
                        race_refuse_ctr_q <= race_refuse_ctr_q + 32'd1;
                    end
                end
            end
            if (fill_ok_c) begin
                fill_ctr_q <= fill_ctr_q + 32'd1;
            end else if (fill_valid_i) begin
                fill_refused_ctr_q <= fill_refused_ctr_q + 32'd1;
            end
            if (evict_refused_o) begin
                evict_refused_ctr_q <= evict_refused_ctr_q + 32'd1;
            end
            if (|inv_entry_mask_c) begin
                inv_ctr_q <= inv_ctr_q + 32'd1;
            end
            if (!MUT_NO_SCRUB &&
                ((|inv_entry_mask_c) ||
                 (fill_ok_c && !(fill_merge0_c || fill_merge1_c) && (fill_sector_mask_i != 4'b1111)))) begin
                scrub_ctr_q <= scrub_ctr_q + 32'd1;
            end
        end
    end

    logic [4:0] dbg_idx_c;
    assign dbg_idx_c           = {dbg_set_i, dbg_way_i};
    assign dbg_valid_o         = valid_q[dbg_idx_c];
    assign dbg_pa_line_o       = pa_line_q[dbg_idx_c];
    assign dbg_sector_valid_o  = sector_valid_q[dbg_idx_c];
    assign dbg_line_inst_gen_o = line_inst_gen_q[dbg_idx_c];
    assign dbg_line_ver_o      = line_ver_q[dbg_idx_c];
    assign dbg_data_w0_o       = data_mem_q[{dbg_idx_c, 3'd0}];
    assign dbg_spec_o          = spec_q[dbg_idx_c];

    assign hit_ctr_o           = hit_ctr_q;
    assign miss_ctr_o          = miss_ctr_q;
    assign fill_ctr_o          = fill_ctr_q;
    assign fill_refused_ctr_o  = fill_refused_ctr_q;
    assign inv_ctr_o           = inv_ctr_q;
    assign race_refuse_ctr_o   = race_refuse_ctr_q;
    assign scrub_ctr_o         = scrub_ctr_q;
    assign evict_refused_ctr_o = evict_refused_ctr_q;

`ifdef FORMAL
    (* anyconst *) logic [3:0] f_sym_set;
    (* anyconst *) logic [1:0] f_sym_sec;
    logic f_past_valid_q = 1'b0;
    always_ff @(posedge clk_i) begin
        f_past_valid_q <= 1'b1;
    end

    wire [4:0] f_idx0_w = {f_sym_set, 1'b0};
    wire [4:0] f_idx1_w = {f_sym_set, 1'b1};
    wire f_req_inv_match_w =
        inv_all_i ||
        (inv_context_i  && (!inv_context_by_asid_i || (req_asid_i == inv_context_asid_i))) ||
        (inv_page_i     && (req_ppn_c == inv_page_ppn_i)) ||
        (inv_store_i    && (store_line_c    == req_pa_line_c)) ||
        (inv_amo_i      && (amo_line_c      == req_pa_line_c)) ||
        (inv_snoop_i    && (snoop_line_c    == req_pa_line_c)) ||
        (inv_cmo_i      && (cmo_line_c      == req_pa_line_c)) ||
        (inv_l1_evict_i && (l1_evict_line_c == req_pa_line_c));
    wire f_fill_inv_match_w =
        inv_all_i ||
        (inv_context_i  && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
        (inv_page_i     && (fill_ppn_c == inv_page_ppn_i)) ||
        (inv_store_i    && (store_line_c    == fill_pa_line_c)) ||
        (inv_amo_i      && (amo_line_c      == fill_pa_line_c)) ||
        (inv_snoop_i    && (snoop_line_c    == fill_pa_line_c)) ||
        (inv_cmo_i      && (cmo_line_c      == fill_pa_line_c)) ||
        (inv_l1_evict_i && (l1_evict_line_c == fill_pa_line_c)) ||
        (spec_squash_i  && fill_spec_i);

    always @(posedge clk_i) begin : formal_invariants
        if (f_past_valid_q && !rst_i && page_mode_i) begin
            // 3b. Line-Per-Page uniqueness within f_sym_set: no two ways share (PPN, security domain)
            if (valid_q[f_idx0_w] && valid_q[f_idx1_w]) begin
                assert(!((pa_line_q[f_idx0_w][57:6] == pa_line_q[f_idx1_w][57:6]) &&
                         (hart_id_q[f_idx0_w]       == hart_id_q[f_idx1_w])       &&
                         (priv_q[f_idx0_w]          == priv_q[f_idx1_w])          &&
                         (virt_q[f_idx0_w]          == virt_q[f_idx1_w])          &&
                         (vmid_q[f_idx0_w]          == vmid_q[f_idx1_w])          &&
                         (asid_q[f_idx0_w]          == asid_q[f_idx1_w])          &&
                         (perm_gen_q[f_idx0_w]      == perm_gen_q[f_idx1_w])      &&
                         (owner_gen_q[f_idx0_w]     == owner_gen_q[f_idx1_w])));
            end

            // 6a. Pinned lookup hit is never selected as a fill eviction target
            if (req_valid_i && req_pin_i && req_hit_o) begin
                assert(!evict_valid_o || (fill_target_idx_c != {req_set_c, req_hit_way_o}));
            end

            // 7a. Same-cycle coherency override on lookup & fill
            if (req_valid_i && (req_set_c == f_sym_set) && f_req_inv_match_w) begin
                assert(!req_hit_o);
            end
            if ((fill_set_c == f_sym_set) && f_fill_inv_match_w) begin
                assert(!fill_installed_o);
            end
        end
    end

    genvar f_w;
    generate
        for (f_w = 0; f_w < 2; f_w = f_w + 1) begin : g_formal_way
            wire [4:0] f_idx_w = {f_sym_set, f_w[0]};
            always @(posedge clk_i) begin : formal_way_props
                if (f_past_valid_q && !rst_i && page_mode_i) begin
                    // 1. No memory or metadata leakage on invalid entries
                    if (!valid_q[f_idx_w]) begin
                        assert(sector_valid_q[f_idx_w]                  == 4'd0);
                        assert(pa_line_q[f_idx_w]                       == 58'd0);
                        assert(line_inst_gen_q[f_idx_w]                 == 16'd0);
                        assert(line_ver_q[f_idx_w]                      == 16'd0);
                        assert(perm_gen_q[f_idx_w]                      == 16'd0);
                        assert(asid_q[f_idx_w]                          == 16'd0);
                        assert(owner_gen_q[f_idx_w]                     == 16'd0);
                        assert(hart_id_q[f_idx_w]                       == 2'd0);
                        assert(priv_q[f_idx_w]                          == 2'd0);
                        assert(virt_q[f_idx_w]                          == 1'b0);
                        assert(vmid_q[f_idx_w]                          == 14'd0);
                        assert(spec_q[f_idx_w]                          == 1'b0);
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}]   == 64'd0);
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}]   == 64'd0);
                    end

                    // 2. No unpopulated sector data leakage on valid entries
                    if (valid_q[f_idx_w] && !sector_valid_q[f_idx_w][f_sym_sec]) begin
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}] == 64'd0);
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}] == 64'd0);
                    end

                    // 3a. Page-indexed placement invariant
                    if (valid_q[f_idx_w]) begin
                        assert(pa_line_q[f_idx_w][9:6] == f_sym_set);
                    end

                    // 4. No cross-domain or stale-version lookup hit
                    if (req_hit_o && (req_set_c == f_sym_set) && (req_hit_way_o == f_w[0])) begin
                        assert(valid_q[f_idx_w]);
                        assert(pa_line_q[f_idx_w]       == req_pa_line_c);
                        assert(hart_id_q[f_idx_w]       == req_hart_id_i);
                        assert(priv_q[f_idx_w]          == req_priv_i);
                        assert(virt_q[f_idx_w]          == req_virt_i);
                        assert(vmid_q[f_idx_w]          == req_vmid_i);
                        assert(asid_q[f_idx_w]          == req_asid_i);
                        assert(perm_gen_q[f_idx_w]      == req_perm_gen_i);
                        assert(owner_gen_q[f_idx_w]     == req_owner_gen_i);
                        assert(line_inst_gen_q[f_idx_w] == req_line_inst_gen_i);
                        assert(line_ver_q[f_idx_w]      == req_line_ver_i);
                    end

                    // 5. Speculative fills never evict or mutate committed entries
                    if (fill_spec_i && evict_valid_o && (fill_target_idx_c == f_idx_w)) begin
                        assert(spec_q[f_idx_w]);
                    end
                    if (!$past(rst_i) &&
                        $past(fill_spec_i) &&
                        $past(valid_q[f_idx_w]) &&
                        !$past(spec_q[f_idx_w]) &&
                        !$past(inv_entry_mask_c[f_idx_w])) begin
                        assert(valid_q[f_idx_w]);
                        assert(!spec_q[f_idx_w]);
                        assert(pa_line_q[f_idx_w]       == $past(pa_line_q[f_idx_w]));
                        assert(sector_valid_q[f_idx_w]  == $past(sector_valid_q[f_idx_w]));
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}] ==
                               $past(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}]));
                        assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}] ==
                               $past(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}]));
                    end

                    // 6b. Pinned lookup hit entry survives next clock intact
                    if (!$past(rst_i) &&
                        $past(req_valid_i && req_pin_i && req_hit_o) &&
                        ($past(req_set_c) == f_sym_set) &&
                        ($past(req_hit_way_o) == f_w[0])) begin
                        assert(valid_q[f_idx_w]);
                        assert(pa_line_q[f_idx_w] == $past(pa_line_q[f_idx_w]));
                        assert(asid_q[f_idx_w]    == $past(asid_q[f_idx_w]));
                        assert(priv_q[f_idx_w]    == $past(priv_q[f_idx_w]));
                    end

                    // 7b. Same-cycle speculative squash cannot hit a speculative entry
                    if (req_hit_o && (req_set_c == f_sym_set) &&
                        (req_hit_way_o == f_w[0]) && spec_squash_i) begin
                        assert(!spec_q[f_idx_w]);
                    end

                    // 7c. Any invalidated entry becomes invalid on the next cycle unless freshly filled
                    if (!$past(rst_i) &&
                        $past(inv_entry_mask_c[f_idx_w]) &&
                        !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                        assert(!valid_q[f_idx_w]);
                    end
                end
            end
        end
    endgenerate
`endif

endmodule

`default_nettype wire
