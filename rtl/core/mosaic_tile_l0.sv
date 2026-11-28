// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-04 + MP-06 + Wave 11B: Clean-only Tile-L0 Sector Buffer.
//
// Properties enforced:
//   * Legacy mode (`BANKED_EN = 0`, default for W2 / p0..p3 bit-exactness):
//     SETS=16, WAYS=2, 64B line = 4 x 16B sectors (8 x 64-bit words), 2R1W.
//   * Wave 11B Banked mode (`BANKED_EN = 1`, W4..W10):
//     2 independent `pa[6]` even/odd banks (`mosaic_tile_l0_bank`), each an
//     unreset 1R1W synchronous SRAM (`SYNC_DATA_RD = 1`) with 0-wait-cycle tag
//     hit, dual parallel L1D fill ports (`fill_*` + `fill2_*`), shared-line
//     dual-hit read, and single-port byte-exact committed-store update-on-hit
//     (`st_upd_en_i`).
//   * Clean-only & confidence-tiered install: installs ONLY when
//       fill_valid_i && fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
//       (fill_sector_mask_i != 4'b0000) && !same_cycle_inv_fill.
//   * Same-cycle invalidation precedence: any invalidation (inv_store_i,
//     inv_amo_i, inv_snoop_i, inv_cmo_i, inv_context_i, inv_all_i) overrides
//     BOTH same-cycle lookup hit (forces miss/fallback) AND same-cycle fill
//     install AND same-cycle `upd_store_i`.
//   * Exact lookup match on:
//       {valid, pa_line, sector_valid, line_inst_gen, line_ver, perm_gen,
//        asid, owner_gen, hart_id, priv, virt, vmid}.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_L0_MUTANT_IGNORE_INV
//   - MOSAIC_L0_MUTANT_STALE_VER
//   - MOSAIC_L0_MUTANT_NO_SCRUB
//   - MOSAIC_L0_MUTANT_SPEC_EVICT_COMMITTED
//   - MOSAIC_L0_MUTANT_IGNORE_PIN
//   - MOSAIC_L0_MUTANT_CROSS_PRIV_HIT
//   - MOSAIC_L0_MUTANT_ST_UPD_WRONG_BYTE
//   - MOSAIC_L0_MUTANT_ST_UPD_ON_EXT_SNOOP
//   - MOSAIC_L0_MUTANT_L0_BANK_NO_DOMAIN_CHECK

`default_nettype none

module mosaic_tile_l0 #(
    parameter int unsigned SETS           = 16,
    parameter int unsigned WAYS           = 2,
    parameter int unsigned LINES_PER_PAGE = 1,
    parameter bit          BANKED_EN      = 1'b0,
    parameter bit          SYNC_DATA_RD   = 1'b0,
    parameter int unsigned NUM_BANKS      = 2
) (
    input  logic         clk_i,
    input  logic         rst_i,

    // Addressing mode: 0 = line-set (pa[9:6]), 1 = page-indexed LPP
    input  logic         page_mode_i            = 1'b0,
    // Store-write-through update-on-hit enable (0 degrades upd_store_i -> inv_store_i)
    input  logic         st_upd_en_i            = 1'b1,

    // Lookup port 0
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
    output logic [63:0]  req_rdata_q_o,
    output logic         req_hit_way_o,

    // Optional 2nd parallel lookup port
    input  logic         req2_valid_i           = 1'b0,
    input  logic [63:0]  req2_pa_i              = 64'd0,
    input  logic [1:0]   req2_size_i            = 2'd0,
    input  logic [15:0]  req2_line_inst_gen_i   = 16'd0,
    input  logic [15:0]  req2_line_ver_i        = 16'd0,
    input  logic [15:0]  req2_perm_gen_i        = 16'd0,
    input  logic [15:0]  req2_asid_i            = 16'd0,
    input  logic [15:0]  req2_owner_gen_i       = 16'd0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]   req2_hart_id_i         = 2'd0,
    input  logic [1:0]   req2_priv_i            = 2'd0,
    input  logic         req2_virt_i            = 1'b0,
    input  logic [13:0]  req2_vmid_i            = 14'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         req2_hit_o,
    output logic         req2_fallback_o,
    output logic [63:0]  req2_data_o,
    output logic [63:0]  req2_rdata_q_o,
    output logic         req2_hit_way_o,

    // Confidence-tiered clean fill port 0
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

    // Optional 2nd parallel clean fill port (Wave 11B banked mode, default-off)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         fill2_valid_i          = 1'b0,
    input  logic         fill2_clean_ok_i       = 1'b0,
    input  logic [1:0]   fill2_conf_i           = 2'd0,
    input  logic [63:0]  fill2_pa_i             = 64'd0,
    input  logic [3:0]   fill2_sector_mask_i    = 4'd0,
    input  logic [511:0] fill2_data_i           = 512'd0,
    input  logic [15:0]  fill2_line_inst_gen_i  = 16'd0,
    input  logic [15:0]  fill2_line_ver_i       = 16'd0,
    input  logic [15:0]  fill2_perm_gen_i       = 16'd0,
    input  logic [15:0]  fill2_asid_i           = 16'd0,
    input  logic [15:0]  fill2_owner_gen_i      = 16'd0,
    input  logic [1:0]   fill2_hart_id_i        = 2'd0,
    input  logic [1:0]   fill2_priv_i           = 2'd0,
    input  logic         fill2_virt_i           = 1'b0,
    input  logic [13:0]  fill2_vmid_i           = 14'd0,
    input  logic         fill2_spec_i           = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         fill2_installed_o,
    output logic         fill2_rejected_o,

    // Invalidation, clean committed-store update, & speculative squash sources
    input  logic         inv_store_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  inv_store_pa_i,
    input  logic         upd_store_i            = 1'b0,
    input  logic [63:0]  upd_store_pa_i         = 64'd0,
    input  logic [63:0]  upd_store_wdata_i      = 64'd0,
    input  logic [7:0]   upd_store_wstrb_i      = 8'd0,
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
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]   dbg_set_hi_i           = 2'd0,
    input  logic         dbg_way_hi_i           = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         dbg_valid_o,
    output logic [57:0]  dbg_pa_line_o,
    output logic [3:0]   dbg_sector_valid_o,
    output logic [15:0]  dbg_line_inst_gen_o,
    output logic [15:0]  dbg_line_ver_o,
    output logic [63:0]  dbg_data_w0_o,
    output logic         dbg_spec_o,
    output logic         dbg_scrub_pend_o,
    output logic [31:0]  hit_ctr_o,
    output logic [31:0]  miss_ctr_o,
    output logic [31:0]  fill_ctr_o,
    output logic [31:0]  fill_refused_ctr_o,
    output logic [31:0]  inv_ctr_o,
    output logic [31:0]  race_refuse_ctr_o,
    output logic [31:0]  scrub_ctr_o,
    output logic [31:0]  evict_refused_ctr_o
);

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

`ifdef MOSAIC_L0_MUTANT_ST_UPD_WRONG_BYTE
    localparam logic MUT_ST_UPD_WRONG_BYTE = 1'b1;
`else
    localparam logic MUT_ST_UPD_WRONG_BYTE = 1'b0;
`endif

`ifdef MOSAIC_L0_MUTANT_ST_UPD_ON_EXT_SNOOP
    localparam logic MUT_ST_UPD_ON_EXT_SNOOP = 1'b1;
`else
    localparam logic MUT_ST_UPD_ON_EXT_SNOOP = 1'b0;
`endif

    // =========================================================================
    // Generate Mode 0: Legacy Monolithic Path (W2 / p0..p3 100% Bit-Exact)
    // =========================================================================
    generate
        if (!BANKED_EN) begin : g_legacy
            localparam int unsigned SET_W          = (SETS <= 1) ? 1 : $clog2(SETS);
            localparam int unsigned WAY_W          = (WAYS <= 1) ? 1 : $clog2(WAYS);
            localparam int unsigned LINES          = SETS * WAYS;
            localparam int unsigned IDX_W          = (LINES <= 1) ? 1 : $clog2(LINES);
            localparam int unsigned WORDS_PER_LINE = 8;
            localparam int unsigned SUB_W          = ((LINES_PER_PAGE > 1) && (SET_W >= 4)) ? 2 : 0;
            localparam int unsigned PPN_SET_W      = SET_W - SUB_W;
            localparam int unsigned LPP_PER_SET_R  = (LINES_PER_PAGE <= 1) ? 1
                                                   : ((LINES_PER_PAGE + (1 << SUB_W) - 1) >> SUB_W);
            localparam int unsigned LPP_PER_SET    = (LPP_PER_SET_R > WAYS) ? WAYS : LPP_PER_SET_R;
            localparam int unsigned LPP_CNT_W      = $clog2(WAYS + 1);

            // Metadata arrays indexed by {set, way}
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
            /* verilator lint_off UNUSEDSIGNAL */
            logic [SETS-1:0]  plru_q;
            logic [WAY_W-1:0] rr_q            [0:SETS-1];
            /* verilator lint_on UNUSEDSIGNAL */

            // 64-bit word data array: index = {line_idx, word_idx[2:0]}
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
            logic [57:0] req_pa_line_c, req2_pa_line_c, fill_pa_line_c;
            logic [51:0] req_ppn_c, req2_ppn_c, fill_ppn_c;
            logic [57:0] store_line_c, upd_line_c, amo_line_c, snoop_line_c, cmo_line_c, l1_evict_line_c;
            logic [2:0]  upd_word_c;
            logic [1:0]  upd_sec_c;
            logic [SET_W-1:0] req_set_c, req2_set_c, fill_set_c;

            assign req_pa_line_c   = req_pa_i[63:6];
            assign req2_pa_line_c  = req2_pa_i[63:6];
            assign fill_pa_line_c  = fill_pa_i[63:6];
            assign req_ppn_c       = req_pa_i[63:12];
            assign req2_ppn_c      = req2_pa_i[63:12];
            assign fill_ppn_c      = fill_pa_i[63:12];
            assign store_line_c    = inv_store_pa_i[63:6];
            assign upd_line_c      = upd_store_pa_i[63:6];
            assign upd_word_c      = upd_store_pa_i[5:3];
            assign upd_sec_c       = upd_store_pa_i[5:4];
            assign amo_line_c      = inv_amo_pa_i[63:6];
            assign snoop_line_c    = inv_snoop_pa_i[63:6];
            assign cmo_line_c      = inv_cmo_pa_i[63:6];
            assign l1_evict_line_c = inv_l1_evict_pa_i[63:6];

            if (SUB_W == 0) begin : g_set_strict
                assign req_set_c  = page_mode_i ? req_pa_i[12 +: SET_W]  : req_pa_i[6 +: SET_W];
                assign req2_set_c = page_mode_i ? req2_pa_i[12 +: SET_W] : req2_pa_i[6 +: SET_W];
                assign fill_set_c = page_mode_i ? fill_pa_i[12 +: SET_W] : fill_pa_i[6 +: SET_W];
            end else begin : g_set_sub
                assign req_set_c  = page_mode_i
                                  ? {req_pa_i[12 +: PPN_SET_W], req_pa_i[6 +: SUB_W]}
                                  : req_pa_i[6 +: SET_W];
                assign req2_set_c = page_mode_i
                                  ? {req2_pa_i[12 +: PPN_SET_W], req2_pa_i[6 +: SUB_W]}
                                  : req2_pa_i[6 +: SET_W];
                assign fill_set_c = page_mode_i
                                  ? {fill_pa_i[12 +: PPN_SET_W], fill_pa_i[6 +: SUB_W]}
                                  : fill_pa_i[6 +: SET_W];
            end

            // Request sector mask & line-crossing check (Port 0 & Port 1)
            logic [6:0] req_byte_len_c, req2_byte_len_c;
            logic       req_cross_64b_c, req2_cross_64b_c;
            logic [3:0] req_sec_mask_c, req2_sec_mask_c;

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

            always_comb begin : req2_sector_comb
                logic [1:0] sec0;
                req2_byte_len_c  = 7'd1;
                req2_cross_64b_c = 1'b0;
                req2_sec_mask_c  = 4'b0000;
                sec0             = req2_pa_i[5:4];

                case (req2_size_i)
                    2'd0:    req2_byte_len_c = 7'd1;
                    2'd1:    req2_byte_len_c = 7'd2;
                    2'd2:    req2_byte_len_c = 7'd4;
                    default: req2_byte_len_c = 7'd8;
                endcase
                req2_cross_64b_c = (({1'b0, req2_pa_i[5:0]} + req2_byte_len_c) > 7'd64);
                req2_sec_mask_c[sec0] = 1'b1;
                if ((({1'b0, req2_pa_i[3:0]} + req2_byte_len_c[4:0]) > 5'd16) && (sec0 != 2'd3)) begin
                    req2_sec_mask_c[sec0 + 2'd1] = 1'b1;
                end
            end

            logic [LINES-1:0] inv_entry_mask_c;
            logic [LINES-1:0] upd_entry_mask_c;
            logic             inv_any_req_c;
            logic             inv_any_req2_c;
            logic             inv_any_fill_c;
            logic             eff_inv_store_c, eff_upd_store_c, eff_upd_as_inv_c, eff_inv_snoop_c;

            assign eff_inv_store_c  = !MUT_IGNORE_INV && inv_store_i;
            assign eff_upd_store_c  = !MUT_IGNORE_INV && upd_store_i && st_upd_en_i;
            assign eff_upd_as_inv_c = !MUT_IGNORE_INV && upd_store_i && !st_upd_en_i;
            assign eff_inv_snoop_c  = !MUT_IGNORE_INV && inv_snoop_i &&
                                      !(MUT_ST_UPD_ON_EXT_SNOOP && st_upd_en_i);

            assign inv_any_req_c = inv_all_i ||
                                   (inv_context_i    && (!inv_context_by_asid_i || (req_asid_i == inv_context_asid_i))) ||
                                   (inv_page_i       && (req_ppn_c == inv_page_ppn_i)) ||
                                   (eff_inv_store_c  && (store_line_c    == req_pa_line_c)) ||
                                   (eff_upd_store_c  && (upd_line_c      == req_pa_line_c)) ||
                                   (eff_upd_as_inv_c && (upd_line_c      == req_pa_line_c)) ||
                                   (inv_amo_i        && (amo_line_c      == req_pa_line_c)) ||
                                   (eff_inv_snoop_c  && (snoop_line_c    == req_pa_line_c)) ||
                                   (inv_cmo_i        && (cmo_line_c      == req_pa_line_c)) ||
                                   (inv_l1_evict_i   && (l1_evict_line_c == req_pa_line_c));

            assign inv_any_req2_c = inv_all_i ||
                                    (inv_context_i    && (!inv_context_by_asid_i || (req2_asid_i == inv_context_asid_i))) ||
                                    (inv_page_i       && (req2_ppn_c == inv_page_ppn_i)) ||
                                    (eff_inv_store_c  && (store_line_c    == req2_pa_line_c)) ||
                                    (eff_upd_store_c  && (upd_line_c      == req2_pa_line_c)) ||
                                    (eff_upd_as_inv_c && (upd_line_c      == req2_pa_line_c)) ||
                                    (inv_amo_i        && (amo_line_c      == req2_pa_line_c)) ||
                                    (eff_inv_snoop_c  && (snoop_line_c    == req2_pa_line_c)) ||
                                    (inv_cmo_i        && (cmo_line_c      == req2_pa_line_c)) ||
                                    (inv_l1_evict_i   && (l1_evict_line_c == req2_pa_line_c));

            assign inv_any_fill_c = inv_all_i ||
                                    (inv_context_i    && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
                                    (inv_page_i       && (fill_ppn_c == inv_page_ppn_i)) ||
                                    (eff_inv_store_c  && (store_line_c    == fill_pa_line_c)) ||
                                    (eff_upd_store_c  && (upd_line_c      == fill_pa_line_c)) ||
                                    (eff_upd_as_inv_c && (upd_line_c      == fill_pa_line_c)) ||
                                    (inv_amo_i        && (amo_line_c      == fill_pa_line_c)) ||
                                    (eff_inv_snoop_c  && (snoop_line_c    == fill_pa_line_c)) ||
                                    (inv_cmo_i        && (cmo_line_c      == fill_pa_line_c)) ||
                                    (inv_l1_evict_i   && (l1_evict_line_c == fill_pa_line_c)) ||
                                    (spec_squash_i    && fill_spec_i);

            always_comb begin : inv_mask_comb
                inv_entry_mask_c = {LINES{1'b0}};
                upd_entry_mask_c = {LINES{1'b0}};
                for (int unsigned idx = 0; idx < LINES; idx++) begin
                    if (valid_q[idx]) begin
                        if (inv_all_i ||
                            (inv_context_i    && (!inv_context_by_asid_i || (asid_q[idx] == inv_context_asid_i))) ||
                            (inv_page_i       && (pa_line_q[idx][57:6] == inv_page_ppn_i)) ||
                            (eff_inv_store_c  && (pa_line_q[idx] == store_line_c))    ||
                            (eff_upd_as_inv_c && (pa_line_q[idx] == upd_line_c))      ||
                            (eff_upd_store_c  && (pa_line_q[idx] == upd_line_c) && !sector_valid_q[idx][upd_sec_c]) ||
                            (inv_amo_i        && (pa_line_q[idx] == amo_line_c))      ||
                            (eff_inv_snoop_c  && (pa_line_q[idx] == snoop_line_c))    ||
                            (inv_cmo_i        && (pa_line_q[idx] == cmo_line_c))      ||
                            (inv_l1_evict_i   && (pa_line_q[idx] == l1_evict_line_c)) ||
                            (spec_squash_i    && spec_q[idx])) begin
                            inv_entry_mask_c[idx] = 1'b1;
                        end else if (eff_upd_store_c && (pa_line_q[idx] == upd_line_c)) begin
                            upd_entry_mask_c[idx] = 1'b1;
                        end
                    end
                end
            end

            // Lookup hit & data read (Port 0 & Port 1)
            logic [WAYS-1:0]  way_match_c, way_match2_c;
            logic             raw_hit_c, raw_hit2_c;
            logic [WAY_W-1:0] hit_way_c, hit2_way_c;
            logic [IDX_W-1:0] hit_idx_c, hit2_idx_c;
            logic [63:0]      hit_data_c, hit2_data_c;

            always_comb begin : lookup_comb
                logic             ver_ok_v, dom_ok_v, tag_ok_v;
                logic [IDX_W-1:0] r_idx_v;
                logic [WAY_W-1:0] hw_v;
                logic             found_v;
                logic [2:0]       w0, w1;
                logic [127:0]     two_words;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [127:0]     shifted_words;
                /* verilator lint_on UNUSEDSIGNAL */

                ver_ok_v    = 1'b0;
                dom_ok_v    = 1'b0;
                tag_ok_v    = 1'b0;
                r_idx_v     = '0;
                hw_v        = '0;
                found_v     = 1'b0;
                way_match_c = '0;

                for (int unsigned w = 0; w < WAYS; w++) begin
                    r_idx_v = (WAYS == 1) ? IDX_W'(req_set_c) : {req_set_c, w[WAY_W-1:0]};
                    if (MUT_STALE_VER) begin
                        ver_ok_v = 1'b1;
                    end else begin
                        ver_ok_v = (line_inst_gen_q[r_idx_v] == req_line_inst_gen_i) &&
                                   (line_ver_q[r_idx_v]      == req_line_ver_i);
                    end
                    if (MUT_CROSS_PRIV_HIT) begin
                        dom_ok_v = 1'b1;
                    end else begin
                        dom_ok_v = (hart_id_q[r_idx_v] == req_hart_id_i) &&
                                   (priv_q[r_idx_v]    == req_priv_i)    &&
                                   (virt_q[r_idx_v]    == req_virt_i)    &&
                                   (vmid_q[r_idx_v]    == req_vmid_i);
                    end
                    tag_ok_v = valid_q[r_idx_v] &&
                               (pa_line_q[r_idx_v] == req_pa_line_c) &&
                               ((sector_valid_q[r_idx_v] & req_sec_mask_c) == req_sec_mask_c) &&
                               ver_ok_v && dom_ok_v &&
                               (perm_gen_q[r_idx_v]  == req_perm_gen_i) &&
                               (asid_q[r_idx_v]      == req_asid_i) &&
                               (owner_gen_q[r_idx_v] == req_owner_gen_i);
                    way_match_c[w] = tag_ok_v && !req_cross_64b_c;
                    if (!found_v && way_match_c[w]) begin
                        found_v = 1'b1;
                        hw_v    = w[WAY_W-1:0];
                    end
                end

                raw_hit_c = found_v;
                hit_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
                hit_idx_c = (WAYS == 1) ? IDX_W'(req_set_c) : {req_set_c, hit_way_c};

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

            always_comb begin : lookup2_comb
                logic             ver_ok_v, dom_ok_v, tag_ok_v;
                logic [IDX_W-1:0] r_idx_v;
                logic [WAY_W-1:0] hw_v;
                logic             found_v;
                logic [2:0]       w0, w1;
                logic [127:0]     two_words;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [127:0]     shifted_words;
                /* verilator lint_on UNUSEDSIGNAL */

                ver_ok_v     = 1'b0;
                dom_ok_v     = 1'b0;
                tag_ok_v     = 1'b0;
                r_idx_v      = '0;
                hw_v         = '0;
                found_v      = 1'b0;
                way_match2_c = '0;

                for (int unsigned w = 0; w < WAYS; w++) begin
                    r_idx_v = (WAYS == 1) ? IDX_W'(req2_set_c) : {req2_set_c, w[WAY_W-1:0]};
                    if (MUT_STALE_VER) begin
                        ver_ok_v = 1'b1;
                    end else begin
                        ver_ok_v = (line_inst_gen_q[r_idx_v] == req2_line_inst_gen_i) &&
                                   (line_ver_q[r_idx_v]      == req2_line_ver_i);
                    end
                    if (MUT_CROSS_PRIV_HIT) begin
                        dom_ok_v = 1'b1;
                    end else begin
                        dom_ok_v = (hart_id_q[r_idx_v] == req2_hart_id_i) &&
                                   (priv_q[r_idx_v]    == req2_priv_i)    &&
                                   (virt_q[r_idx_v]    == req2_virt_i)    &&
                                   (vmid_q[r_idx_v]    == req2_vmid_i);
                    end
                    tag_ok_v = valid_q[r_idx_v] &&
                               (pa_line_q[r_idx_v] == req2_pa_line_c) &&
                               ((sector_valid_q[r_idx_v] & req2_sec_mask_c) == req2_sec_mask_c) &&
                               ver_ok_v && dom_ok_v &&
                               (perm_gen_q[r_idx_v]  == req2_perm_gen_i) &&
                               (asid_q[r_idx_v]      == req2_asid_i) &&
                               (owner_gen_q[r_idx_v] == req2_owner_gen_i);
                    way_match2_c[w] = tag_ok_v && !req2_cross_64b_c;
                    if (!found_v && way_match2_c[w]) begin
                        found_v = 1'b1;
                        hw_v    = w[WAY_W-1:0];
                    end
                end

                raw_hit2_c = found_v;
                hit2_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
                hit2_idx_c = (WAYS == 1) ? IDX_W'(req2_set_c) : {req2_set_c, hit2_way_c};

                w0 = req2_pa_i[5:3];
                w1 = (w0 == 3'd7) ? 3'd7 : (w0 + 3'd1);
                two_words     = {data_mem_q[{hit2_idx_c, w1}], data_mem_q[{hit2_idx_c, w0}]};
                shifted_words = two_words >> {req2_pa_i[2:0], 3'b000};
                case (req2_size_i)
                    2'd0:    hit2_data_c = {56'd0, shifted_words[7:0]};
                    2'd1:    hit2_data_c = {48'd0, shifted_words[15:0]};
                    2'd2:    hit2_data_c = {32'd0, shifted_words[31:0]};
                    default: hit2_data_c = shifted_words[63:0];
                endcase
            end

            logic req_inv_blocked_c, req2_inv_blocked_c;
            assign req_inv_blocked_c  = inv_any_req_c || inv_entry_mask_c[hit_idx_c];
            assign req_hit_o          = req_valid_i && raw_hit_c && !req_inv_blocked_c;
            assign req_fallback_o     = req_valid_i && !req_hit_o;
            assign req_data_o         = req_hit_o ? hit_data_c : 64'd0;
            assign req_rdata_q_o      = 64'd0;
            assign req_hit_way_o      = hit_way_c[0];

            assign req2_inv_blocked_c = inv_any_req2_c || inv_entry_mask_c[hit2_idx_c];
            assign req2_hit_o         = req2_valid_i && raw_hit2_c && !req2_inv_blocked_c;
            assign req2_fallback_o    = req2_valid_i && !req2_hit_o;
            assign req2_data_o        = req2_hit_o ? hit2_data_c : 64'd0;
            assign req2_rdata_q_o     = 64'd0;
            assign req2_hit_way_o     = hit2_way_c[0];

            // Fill victim selection & eviction-security gating
            logic [WAYS-1:0]  fill_merge_c;
            logic [WAY_W-1:0] fill_way_c;
            logic [IDX_W-1:0] fill_target_idx_c;
            logic             fill_base_ok_c;
            logic             fill_refuse_evict_c;
            logic             fill_ok_c;
            logic             fill_evicts_c;

            always_comb begin : fill_decide_comb
                logic [WAYS-1:0]      dom_match_v, merge_raw_v, same_page_v;
                logic [WAYS-1:0]      way_free_v, way_pin_v, way_spblk_v, way_evict_v;
                logic                 spec_conflict_v, merge_found_v, free_found_v;
                logic                 sp_found_v, ev_found_v, sp_spec_found_v;
                logic [WAY_W-1:0]     merge_w_v, free_w_v, sp_w_v, ev_w_v, sp_spec_w_v, vict_w_v, alt2_v;
                logic [LPP_CNT_W-1:0] sp_cnt_v;
                logic [IDX_W-1:0]     f_idx_v, r_idx_v;

                dom_match_v     = '0;
                merge_raw_v     = '0;
                fill_merge_c    = '0;
                same_page_v     = '0;
                way_free_v      = '0;
                way_pin_v       = '0;
                way_spblk_v     = '0;
                way_evict_v     = '0;
                spec_conflict_v = 1'b0;
                merge_found_v   = 1'b0;
                free_found_v    = 1'b0;
                sp_found_v      = 1'b0;
                ev_found_v      = 1'b0;
                sp_spec_found_v = 1'b0;
                merge_w_v       = '0;
                free_w_v        = '0;
                sp_w_v          = '0;
                ev_w_v          = '0;
                sp_spec_w_v     = '0;
                vict_w_v        = (WAYS == 2) ? WAY_W'(plru_q[fill_set_c]) : rr_q[fill_set_c];
                alt2_v          = WAY_W'(~plru_q[fill_set_c]);
                sp_cnt_v        = '0;
                f_idx_v         = '0;
                r_idx_v         = '0;

                fill_base_ok_c = fill_valid_i && fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
                                 (fill_sector_mask_i != 4'b0000) && !inv_any_fill_c;

                for (int unsigned w = 0; w < WAYS; w++) begin
                    f_idx_v = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, w[WAY_W-1:0]};
                    r_idx_v = (WAYS == 1) ? IDX_W'(req_set_c)  : {req_set_c,  w[WAY_W-1:0]};

                    dom_match_v[w] = (hart_id_q[f_idx_v]   == fill_hart_id_i)  &&
                                     (priv_q[f_idx_v]      == fill_priv_i)     &&
                                     (virt_q[f_idx_v]      == fill_virt_i)     &&
                                     (vmid_q[f_idx_v]      == fill_vmid_i)     &&
                                     (perm_gen_q[f_idx_v]  == fill_perm_gen_i) &&
                                     (asid_q[f_idx_v]      == fill_asid_i)     &&
                                     (owner_gen_q[f_idx_v] == fill_owner_gen_i);

                    merge_raw_v[w] = valid_q[f_idx_v] && !inv_entry_mask_c[f_idx_v] &&
                                     (pa_line_q[f_idx_v]       == fill_pa_line_c) &&
                                     (line_inst_gen_q[f_idx_v] == fill_line_inst_gen_i) &&
                                     (line_ver_q[f_idx_v]      == fill_line_ver_i) &&
                                     dom_match_v[w];

                    if (!MUT_SPEC_EVICT_COMMITTED && fill_spec_i && merge_raw_v[w] && !spec_q[f_idx_v]) begin
                        spec_conflict_v = 1'b1;
                    end
                    fill_merge_c[w] = merge_raw_v[w] &&
                                      (!fill_spec_i || spec_q[f_idx_v] || MUT_SPEC_EVICT_COMMITTED);

                    same_page_v[w] = page_mode_i && valid_q[f_idx_v] && !inv_entry_mask_c[f_idx_v] &&
                                     (pa_line_q[f_idx_v][57:6] == fill_ppn_c) && dom_match_v[w];
                    if (same_page_v[w]) sp_cnt_v = sp_cnt_v + LPP_CNT_W'(1);

                    way_free_v[w]  = !valid_q[f_idx_v] || inv_entry_mask_c[f_idx_v];
                    way_pin_v[w]   = (!MUT_IGNORE_PIN && req_valid_i && req_pin_i && !inv_any_req_c &&
                                      !inv_entry_mask_c[r_idx_v] && way_match_c[w] && (req_set_c == fill_set_c));
                    way_spblk_v[w] = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i &&
                                     valid_q[f_idx_v] && !inv_entry_mask_c[f_idx_v] && !spec_q[f_idx_v];
                    way_evict_v[w] = way_free_v[w] || (!way_pin_v[w] && !way_spblk_v[w]);

                    if (!merge_found_v && fill_merge_c[w]) begin
                        merge_found_v = 1'b1;
                        merge_w_v     = w[WAY_W-1:0];
                    end
                    if (!free_found_v && way_free_v[w]) begin
                        free_found_v = 1'b1;
                        free_w_v     = w[WAY_W-1:0];
                    end
                    if (same_page_v[w] && (!sp_found_v || (!way_evict_v[sp_w_v] && way_evict_v[w]))) begin
                        sp_found_v = 1'b1;
                        sp_w_v     = w[WAY_W-1:0];
                    end
                end

                if (WAYS > 2) begin
                    for (int unsigned off = 0; off < WAYS; off++) begin
                        logic [5:0]       cand_sum;
                        logic [WAY_W-1:0] cand_w;
                        logic [IDX_W-1:0] cand_i;
                        cand_sum = 6'(vict_w_v) + 6'(off);
                        cand_w   = (cand_sum >= 6'(WAYS)) ? WAY_W'(cand_sum - 6'(WAYS)) : WAY_W'(cand_sum);
                        cand_i   = {fill_set_c, cand_w};
                        if (!fill_spec_i && spec_q[cand_i] && way_evict_v[cand_w] && !sp_spec_found_v) begin
                            sp_spec_found_v = 1'b1;
                            sp_spec_w_v     = cand_w;
                        end
                        if (way_evict_v[cand_w] && !ev_found_v) begin
                            ev_found_v = 1'b1;
                            ev_w_v     = cand_w;
                        end
                    end
                end

                fill_refuse_evict_c = 1'b0;
                fill_way_c          = '0;

                if (spec_conflict_v) begin
                    fill_refuse_evict_c = 1'b1;
                    fill_way_c          = ((WAYS == 2) && merge_raw_v[1]) ? WAY_W'(1'b1) : {WAY_W{1'b0}};
                end else if (merge_found_v) begin
                    fill_way_c = merge_w_v;
                end else if (sp_found_v && (32'(sp_cnt_v) >= LPP_PER_SET)) begin
                    fill_way_c = sp_w_v;
                    if (!way_evict_v[sp_w_v]) fill_refuse_evict_c = 1'b1;
                end else if (free_found_v) begin
                    fill_way_c = free_w_v;
                end else if (WAYS == 2) begin
                    if (!fill_spec_i && !spec_q[{fill_set_c, WAY_W'(plru_q[fill_set_c])}] &&
                        spec_q[{fill_set_c, alt2_v}] && way_evict_v[alt2_v]) begin
                        fill_way_c = alt2_v;
                    end else if (way_evict_v[vict_w_v]) begin
                        fill_way_c = vict_w_v;
                    end else if (way_evict_v[alt2_v]) begin
                        fill_way_c = alt2_v;
                    end else begin
                        fill_way_c          = vict_w_v;
                        fill_refuse_evict_c = 1'b1;
                    end
                end else begin
                    if (sp_spec_found_v) begin
                        fill_way_c = sp_spec_w_v;
                    end else if (ev_found_v) begin
                        fill_way_c = ev_w_v;
                    end else begin
                        fill_way_c          = vict_w_v;
                        fill_refuse_evict_c = 1'b1;
                    end
                end

                fill_ok_c         = fill_base_ok_c && !fill_refuse_evict_c;
                fill_target_idx_c = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, fill_way_c};
                fill_evicts_c     = fill_ok_c && !merge_found_v &&
                                    valid_q[fill_target_idx_c] && !inv_entry_mask_c[fill_target_idx_c];
            end

            assign fill_installed_o  = fill_ok_c;
            assign fill_rejected_o   = fill_valid_i && !fill_ok_c;
            assign fill2_installed_o = 1'b0;
            assign fill2_rejected_o  = fill2_valid_i;
            assign evict_valid_o     = fill_evicts_c;
            assign evict_pa_line_o   = fill_evicts_c ? pa_line_q[fill_target_idx_c] : 58'd0;
            assign evict_inst_gen_o  = fill_evicts_c ? line_inst_gen_q[fill_target_idx_c] : 16'd0;
            assign evict_ppn_o       = fill_evicts_c ? pa_line_q[fill_target_idx_c][57:6] : 52'd0;
            assign evict_refused_o   = fill_base_ok_c && fill_refuse_evict_c;

            logic [7:0]  upd_wstrb_eff_c;
            logic [63:0] upd_bitmask_c;
            assign upd_wstrb_eff_c = MUT_ST_UPD_WRONG_BYTE ? 8'hFF : upd_store_wstrb_i;
            assign upd_bitmask_c = {
                {8{upd_wstrb_eff_c[7]}}, {8{upd_wstrb_eff_c[6]}},
                {8{upd_wstrb_eff_c[5]}}, {8{upd_wstrb_eff_c[4]}},
                {8{upd_wstrb_eff_c[3]}}, {8{upd_wstrb_eff_c[2]}},
                {8{upd_wstrb_eff_c[1]}}, {8{upd_wstrb_eff_c[0]}}
            };

            always_ff @(posedge clk_i) begin : seq_state
                if (rst_i) begin
                    valid_q             <= {LINES{1'b0}};
                    virt_q              <= {LINES{1'b0}};
                    spec_q              <= {LINES{1'b0}};
                    plru_q              <= {SETS{1'b0}};
                    for (int unsigned s = 0; s < SETS; s++) begin
                        rr_q[s] <= {WAY_W{1'b0}};
                    end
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
                                    data_mem_q[{idx[IDX_W-1:0], w[2:0]}] <= 64'd0;
                                end
                            end
                        end
                    end

                    for (int unsigned idx = 0; idx < LINES; idx++) begin
                        if (upd_entry_mask_c[idx]) begin
                            for (int unsigned w = 0; w < WORDS_PER_LINE; w++) begin
                                if (w[2:0] == upd_word_c) begin
                                    data_mem_q[{idx[IDX_W-1:0], w[2:0]}] <=
                                        (data_mem_q[{idx[IDX_W-1:0], w[2:0]}] & ~upd_bitmask_c) |
                                        (upd_store_wdata_i & upd_bitmask_c);
                                end
                            end
                        end
                    end

                    if (req_hit_o) begin
                        plru_q[req_set_c] <= ~hit_way_c[0];
                        if (WAYS > 2) begin
                            rr_q[req_set_c] <= (hit_way_c == WAY_W'(WAYS - 1)) ? {WAY_W{1'b0}} : (hit_way_c + WAY_W'(1));
                        end
                        if (req_pin_i && !inv_entry_mask_c[hit_idx_c] &&
                            !(fill_ok_c && (fill_target_idx_c == hit_idx_c))) begin
                            spec_q[hit_idx_c] <= 1'b0;
                        end
                    end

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
                        plru_q[fill_set_c]                 <= ~fill_way_c[0];
                        if (WAYS > 2) begin
                            rr_q[fill_set_c] <= (fill_way_c == WAY_W'(WAYS - 1)) ? {WAY_W{1'b0}} : (fill_way_c + WAY_W'(1));
                        end

                        if (|fill_merge_c) begin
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
                            end else if (!(|fill_merge_c) && !MUT_NO_SCRUB) begin
                                data_mem_q[{fill_target_idx_c, w_even}] <= 64'd0;
                                data_mem_q[{fill_target_idx_c, w_odd}]  <= 64'd0;
                            end
                        end
                    end

                    begin
                        logic [31:0] hit_inc_v, miss_inc_v, race_inc_v;
                        hit_inc_v  = (req_valid_i && req_hit_o ? 32'd1 : 32'd0) +
                                     (req2_valid_i && req2_hit_o ? 32'd1 : 32'd0);
                        miss_inc_v = (req_valid_i && !req_hit_o ? 32'd1 : 32'd0) +
                                     (req2_valid_i && !req2_hit_o ? 32'd1 : 32'd0);
                        race_inc_v = (req_valid_i && !req_hit_o && raw_hit_c && req_inv_blocked_c ? 32'd1 : 32'd0) +
                                     (req2_valid_i && !req2_hit_o && raw_hit2_c && req2_inv_blocked_c ? 32'd1 : 32'd0);
                        if (hit_inc_v  != 32'd0) hit_ctr_q         <= hit_ctr_q         + hit_inc_v;
                        if (miss_inc_v != 32'd0) miss_ctr_q        <= miss_ctr_q        + miss_inc_v;
                        if (race_inc_v != 32'd0) race_refuse_ctr_q <= race_refuse_ctr_q + race_inc_v;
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
                         (fill_ok_c && !(|fill_merge_c) && (fill_sector_mask_i != 4'b1111)))) begin
                        scrub_ctr_q <= scrub_ctr_q + 32'd1;
                    end
                end
            end

            logic [IDX_W-1:0] dbg_idx_c;
            assign dbg_idx_c           = (WAYS == 1) ? IDX_W'(dbg_set_i) : {SET_W'(dbg_set_i), WAY_W'(dbg_way_i)};
            assign dbg_valid_o         = valid_q[dbg_idx_c];
            assign dbg_pa_line_o       = pa_line_q[dbg_idx_c];
            assign dbg_sector_valid_o  = sector_valid_q[dbg_idx_c];
            assign dbg_line_inst_gen_o = line_inst_gen_q[dbg_idx_c];
            assign dbg_line_ver_o      = line_ver_q[dbg_idx_c];
            assign dbg_data_w0_o       = data_mem_q[{dbg_idx_c, 3'd0}];
            assign dbg_spec_o          = spec_q[dbg_idx_c];
            assign dbg_scrub_pend_o    = 1'b0;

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
            (* anyconst *) logic [2:0] f_sym_byte;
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
                (upd_store_i    && (upd_line_c      == req_pa_line_c)) ||
                (inv_amo_i      && (amo_line_c      == req_pa_line_c)) ||
                (inv_snoop_i    && (snoop_line_c    == req_pa_line_c)) ||
                (inv_cmo_i      && (cmo_line_c      == req_pa_line_c)) ||
                (inv_l1_evict_i && (l1_evict_line_c == req_pa_line_c));
            wire f_req2_inv_match_w =
                inv_all_i ||
                (inv_context_i  && (!inv_context_by_asid_i || (req2_asid_i == inv_context_asid_i))) ||
                (inv_page_i     && (req2_ppn_c == inv_page_ppn_i)) ||
                (inv_store_i    && (store_line_c    == req2_pa_line_c)) ||
                (upd_store_i    && (upd_line_c      == req2_pa_line_c)) ||
                (inv_amo_i      && (amo_line_c      == req2_pa_line_c)) ||
                (inv_snoop_i    && (snoop_line_c    == req2_pa_line_c)) ||
                (inv_cmo_i      && (cmo_line_c      == req2_pa_line_c)) ||
                (inv_l1_evict_i && (l1_evict_line_c == req2_pa_line_c));
            wire f_fill_inv_match_w =
                inv_all_i ||
                (inv_context_i  && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
                (inv_page_i     && (fill_ppn_c == inv_page_ppn_i)) ||
                (inv_store_i    && (store_line_c    == fill_pa_line_c)) ||
                (upd_store_i    && (upd_line_c      == fill_pa_line_c)) ||
                (inv_amo_i      && (amo_line_c      == fill_pa_line_c)) ||
                (inv_snoop_i    && (snoop_line_c    == fill_pa_line_c)) ||
                (inv_cmo_i      && (cmo_line_c      == fill_pa_line_c)) ||
                (inv_l1_evict_i && (l1_evict_line_c == fill_pa_line_c)) ||
                (spec_squash_i  && fill_spec_i);

            always @(posedge clk_i) begin : formal_invariants
                if (f_past_valid_q && !rst_i && page_mode_i) begin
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
                    if (req_valid_i && req_pin_i && req_hit_o) begin
                        assert(!evict_valid_o || (fill_target_idx_c != {req_set_c, req_hit_way_o}));
                    end
                    if (req_valid_i && (req_set_c == f_sym_set) && f_req_inv_match_w) begin
                        assert(!req_hit_o);
                    end
                    if (req2_valid_i && (req2_set_c == f_sym_set) && f_req2_inv_match_w) begin
                        assert(!req2_hit_o);
                    end
                    if ((fill_set_c == f_sym_set) && f_fill_inv_match_w) begin
                        assert(!fill_installed_o);
                    end
                end
            end

            genvar f_w;
            for (f_w = 0; f_w < 2; f_w = f_w + 1) begin : g_formal_way
                wire [4:0] f_idx_w = {f_sym_set, f_w[0]};
                always @(posedge clk_i) begin : formal_way_props
                    if (f_past_valid_q && !rst_i && page_mode_i) begin
                        if (!valid_q[f_idx_w]) begin
                            assert(sector_valid_q[f_idx_w]                == 4'd0);
                            assert(pa_line_q[f_idx_w]                     == 58'd0);
                            assert(line_inst_gen_q[f_idx_w]               == 16'd0);
                            assert(line_ver_q[f_idx_w]                    == 16'd0);
                            assert(perm_gen_q[f_idx_w]                    == 16'd0);
                            assert(asid_q[f_idx_w]                        == 16'd0);
                            assert(owner_gen_q[f_idx_w]                   == 16'd0);
                            assert(hart_id_q[f_idx_w]                     == 2'd0);
                            assert(priv_q[f_idx_w]                        == 2'd0);
                            assert(virt_q[f_idx_w]                        == 1'b0);
                            assert(vmid_q[f_idx_w]                        == 14'd0);
                            assert(spec_q[f_idx_w]                        == 1'b0);
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}] == 64'd0);
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}] == 64'd0);
                        end
                        if (valid_q[f_idx_w] && !sector_valid_q[f_idx_w][f_sym_sec]) begin
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}] == 64'd0);
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}] == 64'd0);
                        end
                        if (valid_q[f_idx_w]) begin
                            assert(pa_line_q[f_idx_w][9:6] == f_sym_set);
                        end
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
                        if (req2_hit_o && (req2_set_c == f_sym_set) && (req2_hit_way_o == f_w[0])) begin
                            assert(valid_q[f_idx_w]);
                            assert(pa_line_q[f_idx_w]       == req2_pa_line_c);
                            assert(hart_id_q[f_idx_w]       == req2_hart_id_i);
                            assert(priv_q[f_idx_w]          == req2_priv_i);
                            assert(virt_q[f_idx_w]          == req2_virt_i);
                            assert(vmid_q[f_idx_w]          == req2_vmid_i);
                            assert(asid_q[f_idx_w]          == req2_asid_i);
                            assert(perm_gen_q[f_idx_w]      == req2_perm_gen_i);
                            assert(owner_gen_q[f_idx_w]     == req2_owner_gen_i);
                            assert(line_inst_gen_q[f_idx_w] == req2_line_inst_gen_i);
                            assert(line_ver_q[f_idx_w]      == req2_line_ver_i);
                        end
                        if (fill_spec_i && evict_valid_o && (fill_target_idx_c == f_idx_w)) begin
                            assert(spec_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(fill_spec_i) &&
                            $past(valid_q[f_idx_w]) &&
                            !$past(spec_q[f_idx_w]) &&
                            !$past(inv_entry_mask_c[f_idx_w]) &&
                            !$past(upd_entry_mask_c[f_idx_w])) begin
                            assert(valid_q[f_idx_w]);
                            assert(!spec_q[f_idx_w]);
                            assert(pa_line_q[f_idx_w]       == $past(pa_line_q[f_idx_w]));
                            assert(sector_valid_q[f_idx_w]  == $past(sector_valid_q[f_idx_w]));
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}] ==
                                   $past(data_mem_q[{f_idx_w, f_sym_sec, 1'b0}]));
                            assert(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}] ==
                                   $past(data_mem_q[{f_idx_w, f_sym_sec, 1'b1}]));
                        end
                        if (!$past(rst_i) &&
                            ($past(req_valid_i && req_pin_i && req_hit_o) &&
                             ($past(req_set_c) == f_sym_set) &&
                             ($past(req_hit_way_o) == f_w[0]))) begin
                            assert(valid_q[f_idx_w]);
                            assert(pa_line_q[f_idx_w] == $past(pa_line_q[f_idx_w]));
                            assert(asid_q[f_idx_w]    == $past(asid_q[f_idx_w]));
                            assert(priv_q[f_idx_w]    == $past(priv_q[f_idx_w]));
                        end
                        if (req_hit_o && (req_set_c == f_sym_set) &&
                            (req_hit_way_o == f_w[0]) && spec_squash_i) begin
                            assert(!spec_q[f_idx_w]);
                        end
                        if (req2_hit_o && (req2_set_c == f_sym_set) &&
                            (req2_hit_way_o == f_w[0]) && spec_squash_i) begin
                            assert(!spec_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(inv_entry_mask_c[f_idx_w]) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(!valid_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(upd_entry_mask_c[f_idx_w]) &&
                            !$past(inv_entry_mask_c[f_idx_w]) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(valid_q[f_idx_w]);
                            if ($past(upd_store_wstrb_i[f_sym_byte])) begin
                                assert(data_mem_q[{f_idx_w, $past(upd_word_c)}][f_sym_byte*8 +: 8] ==
                                       $past(upd_store_wdata_i[f_sym_byte*8 +: 8]));
                            end else begin
                                assert(data_mem_q[{f_idx_w, $past(upd_word_c)}][f_sym_byte*8 +: 8] ==
                                       $past(data_mem_q[{f_idx_w, upd_word_c}][f_sym_byte*8 +: 8]));
                            end
                        end
                        if (!$past(rst_i) &&
                            $past(valid_q[f_idx_w]) &&
                            $past(inv_snoop_i) &&
                            ($past(pa_line_q[f_idx_w]) == $past(snoop_line_c)) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(!valid_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(valid_q[f_idx_w]) &&
                            $past(upd_store_i) && !$past(st_upd_en_i) &&
                            ($past(pa_line_q[f_idx_w]) == $past(upd_line_c)) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(!valid_q[f_idx_w]);
                        end
                    end
                end
            end
`endif

        end else begin : g_banked
            // =================================================================
            // Generate Mode 1: Wave 11B Multi-Bank (`pa[6 +: BANK_W]`) Unreset
            // 1R1W Synchronous SRAM Tile-L0 (2-bank or 4-bank `pa[7:6]`)
            // =================================================================
            localparam int unsigned NB        = (NUM_BANKS >= 4) ? 4 : 2;
            localparam int unsigned BANK_W    = (NB == 4) ? 2 : 1;
            localparam int unsigned BANK_SETS = (SETS >= NB) ? (SETS / NB) : 1;

            logic [BANK_W-1:0] p0_bank_c, p1_bank_c, f0_bank_c, f1_bank_c;
            if (BANK_W == 2) begin : g_top_bhash4
                assign p0_bank_c = req_pa_i[7:6]   ^ req_pa_i[9:8]   ^ req_pa_i[11:10]   ^ req_pa_i[13:12];
                assign p1_bank_c = req2_pa_i[7:6]  ^ req2_pa_i[9:8]  ^ req2_pa_i[11:10]  ^ req2_pa_i[13:12];
                assign f0_bank_c = fill_pa_i[7:6]  ^ fill_pa_i[9:8]  ^ fill_pa_i[11:10]  ^ fill_pa_i[13:12];
                assign f1_bank_c = fill2_pa_i[7:6] ^ fill2_pa_i[9:8] ^ fill2_pa_i[11:10] ^ fill2_pa_i[13:12];
            end else begin : g_top_bhash2
                assign p0_bank_c = req_pa_i[6]   ^ req_pa_i[12];
                assign p1_bank_c = req2_pa_i[6]  ^ req2_pa_i[12];
                assign f0_bank_c = fill_pa_i[6]  ^ fill_pa_i[12];
                assign f1_bank_c = fill2_pa_i[6] ^ fill2_pa_i[12];
            end

            // Port 1 (`req2`) sector mask & line-crossing check (for shared-line read)
            logic [6:0] p1_byte_len_c;
            logic       p1_cross_64b_c;
            logic [3:0] p1_sec_mask_c;

            always_comb begin : p1_sec_comb
                logic [1:0] sec0;
                p1_byte_len_c  = 7'd1;
                p1_cross_64b_c = 1'b0;
                p1_sec_mask_c  = 4'b0000;
                sec0           = req2_pa_i[5:4];
                case (req2_size_i)
                    2'd0:    p1_byte_len_c = 7'd1;
                    2'd1:    p1_byte_len_c = 7'd2;
                    2'd2:    p1_byte_len_c = 7'd4;
                    default: p1_byte_len_c = 7'd8;
                endcase
                p1_cross_64b_c = (({1'b0, req2_pa_i[5:0]} + p1_byte_len_c) > 7'd64);
                p1_sec_mask_c[sec0] = 1'b1;
                if ((({1'b0, req2_pa_i[3:0]} + p1_byte_len_c[4:0]) > 5'd16) && (sec0 != 2'd3)) begin
                    p1_sec_mask_c[sec0 + 2'd1] = 1'b1;
                end
            end

            // Lookup arbitration per bank: Port 0 takes priority on its bank;
            // Port 1 uses its own bank when free, or shares Port 0's 512b line
            // read when both target the exact same 64B line & domain!
            logic        b_lk_valid     [NB];
            logic [63:0] b_lk_pa        [NB];
            logic [1:0]  b_lk_size      [NB];
            logic [15:0] b_lk_inst_gen  [NB];
            logic [15:0] b_lk_ver       [NB];
            logic [15:0] b_lk_perm_gen  [NB];
            logic [15:0] b_lk_asid      [NB];
            logic [15:0] b_lk_owner_gen [NB];
            logic [1:0]  b_lk_hart_id   [NB];
            logic [1:0]  b_lk_priv      [NB];
            logic        b_lk_virt      [NB];
            logic [13:0] b_lk_vmid      [NB];
            logic        b_lk_pin       [NB];

            logic        b_lk_hit       [NB];
            /* verilator lint_off UNUSEDSIGNAL */
            logic        b_lk_fallback  [NB];
            /* verilator lint_on UNUSEDSIGNAL */
            logic        b_lk_raw_hit   [NB];
            logic        b_lk_inv_blk   [NB];
            logic        b_lk_hit_way   [NB];
            logic [3:0]  b_lk_hit_sec   [NB];
            logic [63:0] b_lk_data      [NB];
            logic [511:0] b_lk_rline_q  [NB];

            // Fill arbitration per bank (fill0 + fill2 run in parallel on distinct banks)
            logic         b_f_valid     [NB];
            logic         b_f_clean_ok  [NB];
            logic [1:0]   b_f_conf      [NB];
            logic [63:0]  b_f_pa        [NB];
            logic [3:0]   b_f_smask     [NB];
            logic [511:0] b_f_data      [NB];
            logic [15:0]  b_f_inst_gen  [NB];
            logic [15:0]  b_f_ver       [NB];
            logic [15:0]  b_f_perm_gen  [NB];
            logic [15:0]  b_f_asid      [NB];
            logic [15:0]  b_f_owner_gen [NB];
            logic [1:0]   b_f_hart_id   [NB];
            logic [1:0]   b_f_priv      [NB];
            logic         b_f_virt      [NB];
            logic [13:0]  b_f_vmid      [NB];
            logic         b_f_spec      [NB];

            logic         b_f_inst      [NB];
            /* verilator lint_off UNUSEDSIGNAL */
            logic         b_f_rej       [NB];
            /* verilator lint_on UNUSEDSIGNAL */
            logic         b_ev_valid    [NB];
            logic [57:0]  b_ev_line     [NB];
            logic [15:0]  b_ev_igen     [NB];
            logic [51:0]  b_ev_ppn      [NB];
            logic         b_ev_ref      [NB];

            logic         b_dbg_valid   [NB];
            logic [57:0]  b_dbg_line    [NB];
            logic [3:0]   b_dbg_sec     [NB];
            logic [15:0]  b_dbg_igen    [NB];
            logic [15:0]  b_dbg_ver     [NB];
            logic [63:0]  b_dbg_w0      [NB];
            logic         b_dbg_spec    [NB];
            logic         b_dbg_scpend  [NB];

            logic         b_ev_fill     [NB];
            logic         b_ev_fref     [NB];
            logic         b_ev_inv      [NB];
            logic         b_ev_scrub    [NB];
            logic         b_ev_evref    [NB];

            logic p1_own_bank_c;
            assign p1_own_bank_c = req2_valid_i && (!req_valid_i || (p0_bank_c != p1_bank_c));

            logic p0_p1_same_dom_c, p1_shared_hit_c;
            assign p0_p1_same_dom_c = (req2_pa_i[63:6]      == req_pa_i[63:6]) &&
                                      (req2_line_inst_gen_i == req_line_inst_gen_i) &&
                                      (req2_line_ver_i      == req_line_ver_i) &&
                                      (req2_perm_gen_i      == req_perm_gen_i) &&
                                      (req2_asid_i          == req_asid_i) &&
                                      (req2_owner_gen_i     == req_owner_gen_i) &&
                                      (req2_hart_id_i       == req_hart_id_i) &&
                                      (req2_priv_i          == req_priv_i) &&
                                      (req2_virt_i          == req_virt_i) &&
                                      (req2_vmid_i          == req_vmid_i);

            always_comb begin : bank_steer_comb
                for (int b = 0; b < NB; b++) begin
                    if (req_valid_i && (p0_bank_c == b[BANK_W-1:0])) begin
                        b_lk_valid[b]     = 1'b1;
                        b_lk_pa[b]        = req_pa_i;
                        b_lk_size[b]      = req_size_i;
                        b_lk_inst_gen[b]  = req_line_inst_gen_i;
                        b_lk_ver[b]       = req_line_ver_i;
                        b_lk_perm_gen[b]  = req_perm_gen_i;
                        b_lk_asid[b]      = req_asid_i;
                        b_lk_owner_gen[b] = req_owner_gen_i;
                        b_lk_hart_id[b]   = req_hart_id_i;
                        b_lk_priv[b]      = req_priv_i;
                        b_lk_virt[b]      = req_virt_i;
                        b_lk_vmid[b]      = req_vmid_i;
                        b_lk_pin[b]       = req_pin_i;
                    end else if (p1_own_bank_c && (p1_bank_c == b[BANK_W-1:0])) begin
                        b_lk_valid[b]     = 1'b1;
                        b_lk_pa[b]        = req2_pa_i;
                        b_lk_size[b]      = req2_size_i;
                        b_lk_inst_gen[b]  = req2_line_inst_gen_i;
                        b_lk_ver[b]       = req2_line_ver_i;
                        b_lk_perm_gen[b]  = req2_perm_gen_i;
                        b_lk_asid[b]      = req2_asid_i;
                        b_lk_owner_gen[b] = req2_owner_gen_i;
                        b_lk_hart_id[b]   = req2_hart_id_i;
                        b_lk_priv[b]      = req2_priv_i;
                        b_lk_virt[b]      = req2_virt_i;
                        b_lk_vmid[b]      = req2_vmid_i;
                        b_lk_pin[b]       = 1'b0;
                    end else begin
                        b_lk_valid[b]     = 1'b0;
                        b_lk_pa[b]        = 64'd0;
                        b_lk_size[b]      = 2'd0;
                        b_lk_inst_gen[b]  = 16'd0;
                        b_lk_ver[b]       = 16'd0;
                        b_lk_perm_gen[b]  = 16'd0;
                        b_lk_asid[b]      = 16'd0;
                        b_lk_owner_gen[b] = 16'd0;
                        b_lk_hart_id[b]   = 2'd0;
                        b_lk_priv[b]      = 2'd0;
                        b_lk_virt[b]      = 1'b0;
                        b_lk_vmid[b]      = 14'd0;
                        b_lk_pin[b]       = 1'b0;
                    end

                    if (fill_valid_i && (f0_bank_c == b[BANK_W-1:0])) begin
                        b_f_valid[b]     = 1'b1;
                        b_f_clean_ok[b]  = fill_clean_ok_i;
                        b_f_conf[b]      = fill_conf_i;
                        b_f_pa[b]        = fill_pa_i;
                        b_f_smask[b]     = fill_sector_mask_i;
                        b_f_data[b]      = fill_data_i;
                        b_f_inst_gen[b]  = fill_line_inst_gen_i;
                        b_f_ver[b]       = fill_line_ver_i;
                        b_f_perm_gen[b]  = fill_perm_gen_i;
                        b_f_asid[b]      = fill_asid_i;
                        b_f_owner_gen[b] = fill_owner_gen_i;
                        b_f_hart_id[b]   = fill_hart_id_i;
                        b_f_priv[b]      = fill_priv_i;
                        b_f_virt[b]      = fill_virt_i;
                        b_f_vmid[b]      = fill_vmid_i;
                        b_f_spec[b]      = fill_spec_i;
                    end else if (fill2_valid_i && (f1_bank_c == b[BANK_W-1:0])) begin
                        b_f_valid[b]     = 1'b1;
                        b_f_clean_ok[b]  = fill2_clean_ok_i;
                        b_f_conf[b]      = fill2_conf_i;
                        b_f_pa[b]        = fill2_pa_i;
                        b_f_smask[b]     = fill2_sector_mask_i;
                        b_f_data[b]      = fill2_data_i;
                        b_f_inst_gen[b]  = fill2_line_inst_gen_i;
                        b_f_ver[b]       = fill2_line_ver_i;
                        b_f_perm_gen[b]  = fill2_perm_gen_i;
                        b_f_asid[b]      = fill2_asid_i;
                        b_f_owner_gen[b] = fill2_owner_gen_i;
                        b_f_hart_id[b]   = fill2_hart_id_i;
                        b_f_priv[b]      = fill2_priv_i;
                        b_f_virt[b]      = fill2_virt_i;
                        b_f_vmid[b]      = fill2_vmid_i;
                        b_f_spec[b]      = fill2_spec_i;
                    end else begin
                        b_f_valid[b]     = 1'b0;
                        b_f_clean_ok[b]  = 1'b0;
                        b_f_conf[b]      = 2'd0;
                        b_f_pa[b]        = 64'd0;
                        b_f_smask[b]     = 4'd0;
                        b_f_data[b]      = 512'd0;
                        b_f_inst_gen[b]  = 16'd0;
                        b_f_ver[b]       = 16'd0;
                        b_f_perm_gen[b]  = 16'd0;
                        b_f_asid[b]      = 16'd0;
                        b_f_owner_gen[b] = 16'd0;
                        b_f_hart_id[b]   = 2'd0;
                        b_f_priv[b]      = 2'd0;
                        b_f_virt[b]      = 1'b0;
                        b_f_vmid[b]      = 14'd0;
                        b_f_spec[b]      = 1'b0;
                    end
                end
            end

            logic [BANK_W-1:0] dbg_bank_c;
            logic [5:0]        dbg_bset_c;
            logic [2:0]        dbg_bway_c;
            assign dbg_bank_c = dbg_set_i[BANK_W-1:0];
            assign dbg_bset_c = (BANK_W == 2)
                              ? {2'b00, dbg_set_hi_i, dbg_set_i[3:2]}
                              : {1'b0,  dbg_set_hi_i, dbg_set_i[3:1]};
            assign dbg_bway_c = {1'b0, dbg_way_hi_i, dbg_way_i};

            genvar gb;
            for (gb = 0; gb < NB; gb = gb + 1) begin : g_b
                mosaic_tile_l0_bank #(
                    .BANK_W        (BANK_W),
                    .BANK_ID       (gb),
                    .BANK_SETS     (BANK_SETS),
                    .WAYS          (WAYS),
                    .LINES_PER_PAGE(LINES_PER_PAGE),
                    .SYNC_DATA_RD  (SYNC_DATA_RD)
                ) u_bank (
                    .clk_i                (clk_i),
                    .rst_i                (rst_i),
                    .page_mode_i          (page_mode_i),
                    .st_upd_en_i          (st_upd_en_i),
                    .lk_valid_i           (b_lk_valid[gb]),
                    .lk_pa_i              (b_lk_pa[gb]),
                    .lk_size_i            (b_lk_size[gb]),
                    .lk_line_inst_gen_i   (b_lk_inst_gen[gb]),
                    .lk_line_ver_i        (b_lk_ver[gb]),
                    .lk_perm_gen_i        (b_lk_perm_gen[gb]),
                    .lk_asid_i            (b_lk_asid[gb]),
                    .lk_owner_gen_i       (b_lk_owner_gen[gb]),
                    .lk_hart_id_i         (b_lk_hart_id[gb]),
                    .lk_priv_i            (b_lk_priv[gb]),
                    .lk_virt_i            (b_lk_virt[gb]),
                    .lk_vmid_i            (b_lk_vmid[gb]),
                    .lk_pin_i             (b_lk_pin[gb]),
                    .lk_hit_o             (b_lk_hit[gb]),
                    .lk_fallback_o        (b_lk_fallback[gb]),
                    .lk_raw_hit_o         (b_lk_raw_hit[gb]),
                    .lk_inv_blocked_o     (b_lk_inv_blk[gb]),
                    .lk_hit_way_o         (b_lk_hit_way[gb]),
                    .lk_hit_sec_valid_o   (b_lk_hit_sec[gb]),
                    .lk_data_o            (b_lk_data[gb]),
                    .lk_rline_q_o         (b_lk_rline_q[gb]),
                    .fill_valid_i         (b_f_valid[gb]),
                    .fill_clean_ok_i      (b_f_clean_ok[gb]),
                    .fill_conf_i          (b_f_conf[gb]),
                    .fill_pa_i            (b_f_pa[gb]),
                    .fill_sector_mask_i   (b_f_smask[gb]),
                    .fill_data_i          (b_f_data[gb]),
                    .fill_line_inst_gen_i (b_f_inst_gen[gb]),
                    .fill_line_ver_i      (b_f_ver[gb]),
                    .fill_perm_gen_i      (b_f_perm_gen[gb]),
                    .fill_asid_i          (b_f_asid[gb]),
                    .fill_owner_gen_i     (b_f_owner_gen[gb]),
                    .fill_hart_id_i       (b_f_hart_id[gb]),
                    .fill_priv_i          (b_f_priv[gb]),
                    .fill_virt_i          (b_f_virt[gb]),
                    .fill_vmid_i          (b_f_vmid[gb]),
                    .fill_spec_i          (b_f_spec[gb]),
                    .fill_installed_o     (b_f_inst[gb]),
                    .fill_rejected_o      (b_f_rej[gb]),
                    .evict_valid_o        (b_ev_valid[gb]),
                    .evict_pa_line_o      (b_ev_line[gb]),
                    .evict_inst_gen_o     (b_ev_igen[gb]),
                    .evict_ppn_o          (b_ev_ppn[gb]),
                    .evict_refused_o      (b_ev_ref[gb]),
                    .inv_store_i          (inv_store_i),
                    .inv_store_pa_i       (inv_store_pa_i),
                    .upd_store_i          (upd_store_i),
                    .upd_store_pa_i       (upd_store_pa_i),
                    .upd_store_wdata_i    (upd_store_wdata_i),
                    .upd_store_wstrb_i    (upd_store_wstrb_i),
                    .inv_amo_i            (inv_amo_i),
                    .inv_amo_pa_i         (inv_amo_pa_i),
                    .inv_snoop_i          (inv_snoop_i),
                    .inv_snoop_pa_i       (inv_snoop_pa_i),
                    .inv_cmo_i            (inv_cmo_i),
                    .inv_cmo_pa_i         (inv_cmo_pa_i),
                    .inv_l1_evict_i       (inv_l1_evict_i),
                    .inv_l1_evict_pa_i    (inv_l1_evict_pa_i),
                    .inv_page_i           (inv_page_i),
                    .inv_page_ppn_i       (inv_page_ppn_i),
                    .inv_context_i        (inv_context_i),
                    .inv_context_by_asid_i(inv_context_by_asid_i),
                    .inv_context_asid_i   (inv_context_asid_i),
                    .inv_all_i            (inv_all_i),
                    .spec_squash_i        (spec_squash_i),
                    .dbg_set_i            (dbg_bset_c),
                    .dbg_way_i            (dbg_bway_c),
                    .dbg_valid_o          (b_dbg_valid[gb]),
                    .dbg_pa_line_o        (b_dbg_line[gb]),
                    .dbg_sector_valid_o   (b_dbg_sec[gb]),
                    .dbg_line_inst_gen_o  (b_dbg_igen[gb]),
                    .dbg_line_ver_o       (b_dbg_ver[gb]),
                    .dbg_data_w0_o        (b_dbg_w0[gb]),
                    .dbg_spec_o           (b_dbg_spec[gb]),
                    .dbg_scrub_pend_o     (b_dbg_scpend[gb]),
                    .ev_fill_o            (b_ev_fill[gb]),
                    .ev_fill_refused_o    (b_ev_fref[gb]),
                    .ev_inv_o             (b_ev_inv[gb]),
                    .ev_scrub_o           (b_ev_scrub[gb]),
                    .ev_evict_refused_o   (b_ev_evref[gb])
                );
            end

            // Output muxing for Port 0 & Port 1
            assign req_hit_o      = req_valid_i && b_lk_hit[p0_bank_c];
            assign req_fallback_o = req_valid_i && !req_hit_o;
            assign req_hit_way_o  = b_lk_hit_way[p0_bank_c];
            assign req_data_o     = req_hit_o ? b_lk_data[p0_bank_c] : 64'd0;

            logic [3:0] p0_hit_sec_c;
            assign p0_hit_sec_c    = b_lk_hit_sec[p0_bank_c];
            assign p1_shared_hit_c = req2_valid_i && !p1_own_bank_c && req_hit_o &&
                                     p0_p1_same_dom_c && !p1_cross_64b_c &&
                                     ((p0_hit_sec_c & p1_sec_mask_c) == p1_sec_mask_c);

            assign req2_hit_o      = p1_own_bank_c ? b_lk_hit[p1_bank_c] : p1_shared_hit_c;
            assign req2_fallback_o = req2_valid_i && !req2_hit_o;
            assign req2_hit_way_o  = p1_own_bank_c ? b_lk_hit_way[p1_bank_c] : req_hit_way_o;
            assign req2_data_o     = (p1_own_bank_c && req2_hit_o) ? b_lk_data[p1_bank_c] : 64'd0;

            // Registered 1-cycle synchronous read-data extraction (zero wait cycles in core!)
            logic              r0_valid_q;
            logic [BANK_W-1:0] r0_bank_q;
            logic [5:0]        r0_off_q;
            logic [1:0]        r0_size_q;
            logic              r1_valid_q;
            logic [BANK_W-1:0] r1_bank_q;
            logic [5:0]        r1_off_q;
            logic [1:0]        r1_size_q;

            logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, fill_refused_ctr_q;
            logic [31:0] inv_ctr_q, race_refuse_ctr_q, scrub_ctr_q, evict_refused_ctr_q;

            logic        f1_bank_conflict_c;
            assign f1_bank_conflict_c = fill_valid_i && fill2_valid_i && (f0_bank_c == f1_bank_c);

            always_ff @(posedge clk_i) begin : banked_pipe_ctr_ff
                if (rst_i) begin
                    r0_valid_q          <= 1'b0;
                    r0_bank_q           <= {BANK_W{1'b0}};
                    r0_off_q            <= 6'd0;
                    r0_size_q           <= 2'd0;
                    r1_valid_q          <= 1'b0;
                    r1_bank_q           <= {BANK_W{1'b0}};
                    r1_off_q            <= 6'd0;
                    r1_size_q           <= 2'd0;
                    hit_ctr_q           <= 32'd0;
                    miss_ctr_q          <= 32'd0;
                    fill_ctr_q          <= 32'd0;
                    fill_refused_ctr_q  <= 32'd0;
                    inv_ctr_q           <= 32'd0;
                    race_refuse_ctr_q   <= 32'd0;
                    scrub_ctr_q         <= 32'd0;
                    evict_refused_ctr_q <= 32'd0;
                end else begin
                    r0_valid_q <= req_hit_o;
                    r0_bank_q  <= p0_bank_c;
                    r0_off_q   <= req_pa_i[5:0];
                    r0_size_q  <= req_size_i;

                    r1_valid_q <= req2_hit_o;
                    r1_bank_q  <= p1_bank_c;
                    r1_off_q   <= req2_pa_i[5:0];
                    r1_size_q  <= req2_size_i;

                    begin
                        logic [31:0] hit_inc_v, miss_inc_v, race_inc_v, fill_inc_v, fref_inc_v;
                        logic [31:0] inv_inc_v, scrub_inc_v, evref_inc_v;
                        logic        p0_race_v, p1_race_v, inv_any_v;
                        p0_race_v   = req_valid_i && !req_hit_o && b_lk_raw_hit[p0_bank_c] && b_lk_inv_blk[p0_bank_c];
                        p1_race_v   = p1_own_bank_c && !req2_hit_o && b_lk_raw_hit[p1_bank_c] && b_lk_inv_blk[p1_bank_c];
                        hit_inc_v   = (req_hit_o ? 32'd1 : 32'd0) + (req2_hit_o ? 32'd1 : 32'd0);
                        miss_inc_v  = (req_valid_i && !req_hit_o ? 32'd1 : 32'd0) +
                                      (req2_valid_i && !req2_hit_o ? 32'd1 : 32'd0);
                        race_inc_v  = (p0_race_v ? 32'd1 : 32'd0) + (p1_race_v ? 32'd1 : 32'd0);
                        fill_inc_v  = 32'd0;
                        fref_inc_v  = f1_bank_conflict_c ? 32'd1 : 32'd0;
                        inv_any_v   = 1'b0;
                        scrub_inc_v = 32'd0;
                        evref_inc_v = 32'd0;
                        for (int b = 0; b < NB; b++) begin
                            if (b_ev_fill[b])  fill_inc_v  = fill_inc_v  + 32'd1;
                            if (b_ev_fref[b])  fref_inc_v  = fref_inc_v  + 32'd1;
                            if (b_ev_inv[b])   inv_any_v   = 1'b1;
                            if (b_ev_scrub[b]) scrub_inc_v = scrub_inc_v + 32'd1;
                            if (b_ev_evref[b]) evref_inc_v = evref_inc_v + 32'd1;
                        end
                        inv_inc_v = inv_any_v ? 32'd1 : 32'd0;

                        if (hit_inc_v   != 32'd0) hit_ctr_q           <= hit_ctr_q           + hit_inc_v;
                        if (miss_inc_v  != 32'd0) miss_ctr_q          <= miss_ctr_q          + miss_inc_v;
                        if (race_inc_v  != 32'd0) race_refuse_ctr_q   <= race_refuse_ctr_q   + race_inc_v;
                        if (fill_inc_v  != 32'd0) fill_ctr_q          <= fill_ctr_q          + fill_inc_v;
                        if (fref_inc_v  != 32'd0) fill_refused_ctr_q  <= fill_refused_ctr_q  + fref_inc_v;
                        if (inv_inc_v   != 32'd0) inv_ctr_q           <= inv_ctr_q           + inv_inc_v;
                        if (scrub_inc_v != 32'd0) scrub_ctr_q         <= scrub_ctr_q         + scrub_inc_v;
                        if (evref_inc_v != 32'd0) evict_refused_ctr_q <= evict_refused_ctr_q + evref_inc_v;
                    end
                end
            end

            // Extract unsigned 64-bit word from registered bank line read
            always_comb begin : sync_extract_comb
                logic [511:0] line0_v, line1_v;
                logic [2:0]   w0a, w0b, w1a, w1b;
                logic [127:0] tw0, tw1;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [127:0] sh0, sh1;
                /* verilator lint_on UNUSEDSIGNAL */

                line0_v = b_lk_rline_q[r0_bank_q];
                w0a     = r0_off_q[5:3];
                w0b     = (w0a == 3'd7) ? 3'd7 : (w0a + 3'd1);
                tw0     = {line0_v[w0b * 64 +: 64], line0_v[w0a * 64 +: 64]};
                sh0     = tw0 >> {r0_off_q[2:0], 3'b000};
                if (!r0_valid_q) begin
                    req_rdata_q_o = 64'd0;
                end else begin
                    case (r0_size_q)
                        2'd0:    req_rdata_q_o = {56'd0, sh0[7:0]};
                        2'd1:    req_rdata_q_o = {48'd0, sh0[15:0]};
                        2'd2:    req_rdata_q_o = {32'd0, sh0[31:0]};
                        default: req_rdata_q_o = sh0[63:0];
                    endcase
                end

                line1_v = b_lk_rline_q[r1_bank_q];
                w1a     = r1_off_q[5:3];
                w1b     = (w1a == 3'd7) ? 3'd7 : (w1a + 3'd1);
                tw1     = {line1_v[w1b * 64 +: 64], line1_v[w1a * 64 +: 64]};
                sh1     = tw1 >> {r1_off_q[2:0], 3'b000};
                if (!r1_valid_q) begin
                    req2_rdata_q_o = 64'd0;
                end else begin
                    case (r1_size_q)
                        2'd0:    req2_rdata_q_o = {56'd0, sh1[7:0]};
                        2'd1:    req2_rdata_q_o = {48'd0, sh1[15:0]};
                        2'd2:    req2_rdata_q_o = {32'd0, sh1[31:0]};
                        default: req2_rdata_q_o = sh1[63:0];
                    endcase
                end
            end

            // Fill & eviction status outputs
            assign fill_installed_o  = fill_valid_i && b_f_inst[f0_bank_c];
            assign fill_rejected_o   = fill_valid_i && !fill_installed_o;
            assign fill2_installed_o = fill2_valid_i && !f1_bank_conflict_c && b_f_inst[f1_bank_c];
            assign fill2_rejected_o  = fill2_valid_i && !fill2_installed_o;

            always_comb begin : evict_mux_comb
                evict_valid_o    = 1'b0;
                evict_pa_line_o  = 58'd0;
                evict_inst_gen_o = 16'd0;
                evict_ppn_o      = 52'd0;
                evict_refused_o  = 1'b0;
                for (int b = 0; b < NB; b++) begin
                    if (b_ev_ref[b]) evict_refused_o = 1'b1;
                    if (!evict_valid_o && b_ev_valid[b]) begin
                        evict_valid_o    = 1'b1;
                        evict_pa_line_o  = b_ev_line[b];
                        evict_inst_gen_o = b_ev_igen[b];
                        evict_ppn_o      = b_ev_ppn[b];
                    end
                end
            end

            assign dbg_valid_o         = b_dbg_valid[dbg_bank_c];
            assign dbg_pa_line_o       = b_dbg_line[dbg_bank_c];
            assign dbg_sector_valid_o  = b_dbg_sec[dbg_bank_c];
            assign dbg_line_inst_gen_o = b_dbg_igen[dbg_bank_c];
            assign dbg_line_ver_o      = b_dbg_ver[dbg_bank_c];
            assign dbg_data_w0_o       = b_dbg_w0[dbg_bank_c];
            assign dbg_spec_o          = b_dbg_spec[dbg_bank_c];
            assign dbg_scrub_pend_o    = b_dbg_scpend[dbg_bank_c];

            assign hit_ctr_o           = hit_ctr_q;
            assign miss_ctr_o          = miss_ctr_q;
            assign fill_ctr_o          = fill_ctr_q;
            assign fill_refused_ctr_o  = fill_refused_ctr_q;
            assign inv_ctr_o           = inv_ctr_q;
            assign race_refuse_ctr_o   = race_refuse_ctr_q;
            assign scrub_ctr_o         = scrub_ctr_q;
            assign evict_refused_ctr_o = evict_refused_ctr_q;

`ifdef FORMAL
            logic fb_past_valid_q = 1'b0;
            always_ff @(posedge clk_i) begin
                fb_past_valid_q <= 1'b1;
            end

            always @(posedge clk_i) begin : formal_banked_top_props
                if (fb_past_valid_q && !rst_i && page_mode_i) begin
                    // Same-bank different-line conflict never lets req2 hit falsely
                    if (req_valid_i && req2_valid_i && (p0_bank_c == p1_bank_c) &&
                        (req_pa_i[63:6] != req2_pa_i[63:6])) begin
                        assert(!req2_hit_o);
                    end
                    // Same-bank same-line cross-domain req2 never shares req's hit
                    if (req_valid_i && req2_valid_i && (p0_bank_c == p1_bank_c) &&
                        !p0_p1_same_dom_c) begin
                        assert(!req2_hit_o);
                    end
                    // Fallback outputs are exact complements of hit outputs
                    assert(req_fallback_o  == (req_valid_i  && !req_hit_o));
                    assert(req2_fallback_o == (req2_valid_i && !req2_hit_o));
                    // Registered sync data is strictly zero after a miss cycle
                    if (!$past(rst_i) && !$past(req_hit_o)) begin
                        assert(req_rdata_q_o == 64'd0);
                    end
                    if (!$past(rst_i) && !$past(req2_hit_o)) begin
                        assert(req2_rdata_q_o == 64'd0);
                    end
                end
            end
`endif
        end
    endgenerate

endmodule

`default_nettype wire
