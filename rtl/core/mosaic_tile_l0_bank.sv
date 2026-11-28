// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 11B: Single-Bank (`pa[6] == BANK_ID`) Unreset 1R1W SRAM
// Slice for Banked Multi-Line Zero-Wait Tile-L0 (`mosaic_tile_l0`).
//
// Key Silicon & Security Properties:
//   * Strict unreset bulk storage (`data_mem_q`, tag/domain metadata, and
//     `sram_rline_q`) in a dedicated clock-only `always_ff @(posedge clk_i)`
//     with NO `if (rst_i)` -> Slang `[RegisterHasNoReset]` clean and native
//     Yosys `0.69+post` `$mem_v2` byte-enabled 1R1W SRAM inference.
//   * Compact resettable control state (`valid_q`, `sector_valid_q`, `spec_q`,
//     `scrub_pend_q`, `sram_clean_q`, `rr_q`, `plru_q`).
//   * 0-wait-cycle combinational tag/domain match (`lk_hit_o`) paired with
//     1-cycle synchronous 512b line read (`lk_rline_q_o`) for zero-latency
//     registered core delivery (`SYNC_DATA_RD=1`).
//   * Single-port byte-exact committed-store update-on-hit (`upd_store_i` when
//     `st_upd_en_i=1`) on populated sectors; multi-way PA-alias or unpopulated
//     sector stores and ALL external snoops / AMOs / CBOs / L1 evictions /
//     page / context / fence invalidations strictly invalidate & zero-scrub.
//   * Native Yosys `0.69+post` compatible (zero `return`-in-`function`).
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

module mosaic_tile_l0_bank #(
    parameter int unsigned BANK_W         = 1,
    parameter int unsigned BANK_ID        = 0,
    parameter int unsigned BANK_SETS      = 16,
    parameter int unsigned WAYS           = 4,
    parameter int unsigned LINES_PER_PAGE = 16,
    parameter bit          SYNC_DATA_RD   = 1'b1
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         page_mode_i,
    input  logic         st_upd_en_i,

    // Single bank lookup port (pre-steered by pa[6] == BANK_ID)
    input  logic         lk_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  lk_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   lk_size_i,
    input  logic [15:0]  lk_line_inst_gen_i,
    input  logic [15:0]  lk_line_ver_i,
    input  logic [15:0]  lk_perm_gen_i,
    input  logic [15:0]  lk_asid_i,
    input  logic [15:0]  lk_owner_gen_i,
    input  logic [1:0]   lk_hart_id_i,
    input  logic [1:0]   lk_priv_i,
    input  logic         lk_virt_i,
    input  logic [13:0]  lk_vmid_i,
    input  logic         lk_pin_i,
    output logic         lk_hit_o,
    output logic         lk_fallback_o,
    output logic         lk_raw_hit_o,
    output logic         lk_inv_blocked_o,
    output logic         lk_hit_way_o,
    output logic [3:0]   lk_hit_sec_valid_o,
    output logic [63:0]  lk_data_o,
    output logic [511:0] lk_rline_q_o,

    // Single bank fill port (pre-steered by pa[6] == BANK_ID)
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
    input  logic [1:0]   fill_hart_id_i,
    input  logic [1:0]   fill_priv_i,
    input  logic         fill_virt_i,
    input  logic [13:0]  fill_vmid_i,
    input  logic         fill_spec_i,
    output logic         fill_installed_o,
    output logic         fill_rejected_o,
    output logic         evict_valid_o,
    output logic [57:0]  evict_pa_line_o,
    output logic [15:0]  evict_inst_gen_o,
    output logic [51:0]  evict_ppn_o,
    output logic         evict_refused_o,

    // Invalidation & clean committed-store byte update (bank-filtered / global)
    input  logic         inv_store_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  inv_store_pa_i,
    input  logic         upd_store_i,
    input  logic [63:0]  upd_store_pa_i,
    input  logic [63:0]  upd_store_wdata_i,
    input  logic [7:0]   upd_store_wstrb_i,
    input  logic         inv_amo_i,
    input  logic [63:0]  inv_amo_pa_i,
    input  logic         inv_snoop_i,
    input  logic [63:0]  inv_snoop_pa_i,
    input  logic         inv_cmo_i,
    input  logic [63:0]  inv_cmo_pa_i,
    input  logic         inv_l1_evict_i,
    input  logic [63:0]  inv_l1_evict_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         inv_page_i,
    input  logic [51:0]  inv_page_ppn_i,
    input  logic         inv_context_i,
    input  logic         inv_context_by_asid_i,
    input  logic [15:0]  inv_context_asid_i,
    input  logic         inv_all_i,
    input  logic         spec_squash_i,

    // Debug & event pulses
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [5:0]   dbg_set_i,
    input  logic [2:0]   dbg_way_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         dbg_valid_o,
    output logic [57:0]  dbg_pa_line_o,
    output logic [3:0]   dbg_sector_valid_o,
    output logic [15:0]  dbg_line_inst_gen_o,
    output logic [15:0]  dbg_line_ver_o,
    output logic [63:0]  dbg_data_w0_o,
    output logic         dbg_spec_o,
    output logic         dbg_scrub_pend_o,
    output logic         ev_fill_o,
    output logic         ev_fill_refused_o,
    output logic         ev_inv_o,
    output logic         ev_scrub_o,
    output logic         ev_evict_refused_o
);

    localparam logic [BANK_W-1:0] BANK_ID_VEC = BANK_ID[BANK_W-1:0];
    localparam int unsigned BSET_W        = (BANK_SETS <= 1) ? 1 : $clog2(BANK_SETS);
    localparam int unsigned WAY_W         = (WAYS <= 1) ? 1 : $clog2(WAYS);
    localparam int unsigned BANK_LINES    = BANK_SETS * WAYS;
    localparam int unsigned IDX_W         = (BANK_LINES <= 1) ? 1 : $clog2(BANK_LINES);
    localparam int unsigned BANK_SUB_W    = ((LINES_PER_PAGE > (WAYS << BANK_W)) && (BSET_W >= 2)) ? 1 : 0;
    localparam int unsigned PPN_SET_W     = BSET_W - BANK_SUB_W;
    localparam int unsigned SUB_DIV       = 1 << (BANK_W + BANK_SUB_W);
    localparam int unsigned LPP_PER_SET_R = (LINES_PER_PAGE <= 1) ? 1
                                          : ((LINES_PER_PAGE + SUB_DIV - 1) >> (BANK_W + BANK_SUB_W));
    localparam int unsigned LPP_PER_SET   = (LPP_PER_SET_R > WAYS) ? WAYS : LPP_PER_SET_R;
    localparam int unsigned LPP_CNT_W     = $clog2(WAYS + 1);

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

`ifdef MOSAIC_L0_MUTANT_L0_BANK_NO_DOMAIN_CHECK
    localparam logic MUT_BANK_NO_DOM = (BANK_ID == 1) ? 1'b1 : 1'b0;
`else
    localparam logic MUT_BANK_NO_DOM = 1'b0;
`endif

    // -------------------------------------------------------------------------
    // Compact Resettable Control State
    // -------------------------------------------------------------------------
    logic [BANK_LINES-1:0] valid_q;
    logic [3:0]            sector_valid_q [0:BANK_LINES-1];
    logic [BANK_LINES-1:0] spec_q;
    logic [BANK_LINES-1:0] scrub_pend_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [BANK_LINES-1:0] sram_clean_q;
    logic [BANK_SETS-1:0]  plru_q;
    logic [WAY_W-1:0]      rr_q           [0:BANK_SETS-1];
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------------------------------------
    // Unreset Bulk 1R1W SRAM Data & Tag/Domain Metadata (clock-only always_ff)
    // -------------------------------------------------------------------------
    logic [511:0]          data_mem_q      [0:BANK_LINES-1];
    logic [511:0]          sram_rline_q;
    logic [57:0]           pa_line_q       [0:BANK_LINES-1];
    logic [15:0]           line_inst_gen_q [0:BANK_LINES-1];
    logic [15:0]           line_ver_q      [0:BANK_LINES-1];
    logic [15:0]           perm_gen_q      [0:BANK_LINES-1];
    logic [15:0]           asid_q          [0:BANK_LINES-1];
    logic [15:0]           owner_gen_q     [0:BANK_LINES-1];
    logic [1:0]            hart_id_q       [0:BANK_LINES-1];
    logic [1:0]            priv_q          [0:BANK_LINES-1];
    logic [BANK_LINES-1:0] virt_q;
    logic [13:0]           vmid_q          [0:BANK_LINES-1];

    // Derived line/page/set identities
    logic [57:0]       lk_pa_line_c, fill_pa_line_c;
    logic [51:0]       lk_ppn_c, fill_ppn_c;
    logic [57:0]       store_line_c, upd_line_c, amo_line_c, snoop_line_c, cmo_line_c, l1_evict_line_c;
    logic [2:0]        upd_word_c;
    logic [1:0]        upd_sec_c;
    logic [BSET_W-1:0] lk_set_c, fill_set_c;

    assign lk_pa_line_c    = lk_pa_i[63:6];
    assign fill_pa_line_c  = fill_pa_i[63:6];
    assign lk_ppn_c        = lk_pa_i[63:12];
    assign fill_ppn_c      = fill_pa_i[63:12];
    assign store_line_c    = inv_store_pa_i[63:6];
    assign upd_line_c      = upd_store_pa_i[63:6];
    assign upd_word_c      = upd_store_pa_i[5:3];
    assign upd_sec_c       = upd_store_pa_i[5:4];
    assign amo_line_c      = inv_amo_pa_i[63:6];
    assign snoop_line_c    = inv_snoop_pa_i[63:6];
    assign cmo_line_c      = inv_cmo_pa_i[63:6];
    assign l1_evict_line_c = inv_l1_evict_pa_i[63:6];

    // XOR-hashed bank selector (eliminates 64B..8KiB power-of-2 array stride bank conflicts)
    logic [BANK_W-1:0] lk_bank_c, fill_bank_c;
    logic [BANK_W-1:0] store_bank_c, upd_bank_c, amo_bank_c, snoop_bank_c, cmo_bank_c, l1_evict_bank_c;
    generate
        if (BANK_W == 2) begin : g_bhash4
            assign lk_bank_c       = lk_pa_i[7:6]           ^ lk_pa_i[9:8]           ^ lk_pa_i[11:10]           ^ lk_pa_i[13:12];
            assign fill_bank_c     = fill_pa_i[7:6]         ^ fill_pa_i[9:8]         ^ fill_pa_i[11:10]         ^ fill_pa_i[13:12];
            assign store_bank_c    = inv_store_pa_i[7:6]    ^ inv_store_pa_i[9:8]    ^ inv_store_pa_i[11:10]    ^ inv_store_pa_i[13:12];
            assign upd_bank_c      = upd_store_pa_i[7:6]    ^ upd_store_pa_i[9:8]    ^ upd_store_pa_i[11:10]    ^ upd_store_pa_i[13:12];
            assign amo_bank_c      = inv_amo_pa_i[7:6]      ^ inv_amo_pa_i[9:8]      ^ inv_amo_pa_i[11:10]      ^ inv_amo_pa_i[13:12];
            assign snoop_bank_c    = inv_snoop_pa_i[7:6]    ^ inv_snoop_pa_i[9:8]    ^ inv_snoop_pa_i[11:10]    ^ inv_snoop_pa_i[13:12];
            assign cmo_bank_c      = inv_cmo_pa_i[7:6]      ^ inv_cmo_pa_i[9:8]      ^ inv_cmo_pa_i[11:10]      ^ inv_cmo_pa_i[13:12];
            assign l1_evict_bank_c = inv_l1_evict_pa_i[7:6] ^ inv_l1_evict_pa_i[9:8] ^ inv_l1_evict_pa_i[11:10] ^ inv_l1_evict_pa_i[13:12];
        end else begin : g_bhash2
            assign lk_bank_c       = lk_pa_i[6]           ^ lk_pa_i[12];
            assign fill_bank_c     = fill_pa_i[6]         ^ fill_pa_i[12];
            assign store_bank_c    = inv_store_pa_i[6]    ^ inv_store_pa_i[12];
            assign upd_bank_c      = upd_store_pa_i[6]    ^ upd_store_pa_i[12];
            assign amo_bank_c      = inv_amo_pa_i[6]      ^ inv_amo_pa_i[12];
            assign snoop_bank_c    = inv_snoop_pa_i[6]    ^ inv_snoop_pa_i[12];
            assign cmo_bank_c      = inv_cmo_pa_i[6]      ^ inv_cmo_pa_i[12];
            assign l1_evict_bank_c = inv_l1_evict_pa_i[6] ^ inv_l1_evict_pa_i[12];
        end
    endgenerate

    generate
        if (BANK_SETS <= 1) begin : g_bset_single
            assign lk_set_c   = {BSET_W{1'b0}};
            assign fill_set_c = {BSET_W{1'b0}};
        end else if (BANK_SUB_W == 0) begin : g_bset_strict
            assign lk_set_c   = page_mode_i ? lk_pa_i[12 +: BSET_W]   : lk_pa_i[(6 + BANK_W) +: BSET_W];
            assign fill_set_c = page_mode_i ? fill_pa_i[12 +: BSET_W] : fill_pa_i[(6 + BANK_W) +: BSET_W];
        end else begin : g_bset_sub
            assign lk_set_c   = page_mode_i
                              ? {lk_pa_i[12 +: PPN_SET_W], lk_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                              : lk_pa_i[(6 + BANK_W) +: BSET_W];
            assign fill_set_c = page_mode_i
                              ? {fill_pa_i[12 +: PPN_SET_W], fill_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                              : fill_pa_i[(6 + BANK_W) +: BSET_W];
        end
    endgenerate

    // Lookup sector mask & 64B line-crossing check
    logic [6:0] lk_byte_len_c;
    logic       lk_cross_64b_c;
    logic [3:0] lk_sec_mask_c;

    always_comb begin : lk_sector_comb
        logic [1:0] sec0;
        lk_byte_len_c  = 7'd1;
        lk_cross_64b_c = 1'b0;
        lk_sec_mask_c  = 4'b0000;
        sec0           = lk_pa_i[5:4];
        case (lk_size_i)
            2'd0:    lk_byte_len_c = 7'd1;
            2'd1:    lk_byte_len_c = 7'd2;
            2'd2:    lk_byte_len_c = 7'd4;
            default: lk_byte_len_c = 7'd8;
        endcase
        lk_cross_64b_c = (({1'b0, lk_pa_i[5:0]} + lk_byte_len_c) > 7'd64);
        lk_sec_mask_c[sec0] = 1'b1;
        if ((({1'b0, lk_pa_i[3:0]} + lk_byte_len_c[4:0]) > 5'd16) && (sec0 != 2'd3)) begin
            lk_sec_mask_c[sec0 + 2'd1] = 1'b1;
        end
    end

    // Effective invalidation & store-update gating
    logic eff_inv_store_c, eff_upd_store_c, eff_upd_as_inv_c, eff_inv_snoop_c;
    assign eff_inv_store_c  = !MUT_IGNORE_INV && inv_store_i && (store_bank_c == BANK_ID_VEC);
    assign eff_upd_store_c  = !MUT_IGNORE_INV && upd_store_i && st_upd_en_i && (upd_bank_c == BANK_ID_VEC);
    assign eff_upd_as_inv_c = !MUT_IGNORE_INV && upd_store_i && !st_upd_en_i && (upd_bank_c == BANK_ID_VEC);
    assign eff_inv_snoop_c  = !MUT_IGNORE_INV && inv_snoop_i &&
                              !(MUT_ST_UPD_ON_EXT_SNOOP && st_upd_en_i) &&
                              (snoop_bank_c == BANK_ID_VEC);

    logic eff_inv_amo_c, eff_inv_cmo_c, eff_inv_l1_evict_c;
    assign eff_inv_amo_c      = inv_amo_i      && (amo_bank_c      == BANK_ID_VEC);
    assign eff_inv_cmo_c      = inv_cmo_i      && (cmo_bank_c      == BANK_ID_VEC);
    assign eff_inv_l1_evict_c = inv_l1_evict_i && (l1_evict_bank_c == BANK_ID_VEC);

    logic inv_any_lk_c, inv_any_fill_c;
    assign inv_any_lk_c = inv_all_i ||
                          (inv_context_i      && (!inv_context_by_asid_i || (lk_asid_i == inv_context_asid_i))) ||
                          (inv_page_i         && (lk_ppn_c == inv_page_ppn_i)) ||
                          (eff_inv_store_c    && (store_line_c    == lk_pa_line_c)) ||
                          (eff_upd_store_c    && (upd_line_c      == lk_pa_line_c)) ||
                          (eff_upd_as_inv_c   && (upd_line_c      == lk_pa_line_c)) ||
                          (eff_inv_amo_c      && (amo_line_c      == lk_pa_line_c)) ||
                          (eff_inv_snoop_c    && (snoop_line_c    == lk_pa_line_c)) ||
                          (eff_inv_cmo_c      && (cmo_line_c      == lk_pa_line_c)) ||
                          (eff_inv_l1_evict_c && (l1_evict_line_c == lk_pa_line_c));

    assign inv_any_fill_c = inv_all_i ||
                            (inv_context_i      && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
                            (inv_page_i         && (fill_ppn_c == inv_page_ppn_i)) ||
                            (eff_inv_store_c    && (store_line_c    == fill_pa_line_c)) ||
                            (eff_upd_store_c    && (upd_line_c      == fill_pa_line_c)) ||
                            (eff_upd_as_inv_c   && (upd_line_c      == fill_pa_line_c)) ||
                            (eff_inv_amo_c      && (amo_line_c      == fill_pa_line_c)) ||
                            (eff_inv_snoop_c    && (snoop_line_c    == fill_pa_line_c)) ||
                            (eff_inv_cmo_c      && (cmo_line_c      == fill_pa_line_c)) ||
                            (eff_inv_l1_evict_c && (l1_evict_line_c == fill_pa_line_c)) ||
                            (spec_squash_i      && fill_spec_i);

    // Per-entry invalidation and single-port store-update masks.
    // If >= 2 valid entries in this bank alias the same PA line (cross-domain),
    // degrade store-update strictly to invalidation + zero-scrub so the single
    // SRAM write port never leaves a stale alias in another way.
    logic [BANK_LINES-1:0] inv_entry_mask_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [BANK_LINES-1:0] upd_entry_mask_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                  upd_fire_c;
    logic [IDX_W-1:0]      upd_target_idx_c;

    always_comb begin : inv_upd_mask_comb
        logic [BANK_LINES-1:0] upd_cand_v;
        logic                  upd_seen1_v, upd_multi_v;
        logic [IDX_W-1:0]      upd_idx_v;

        inv_entry_mask_c = {BANK_LINES{1'b0}};
        upd_entry_mask_c = {BANK_LINES{1'b0}};
        upd_cand_v       = {BANK_LINES{1'b0}};
        upd_seen1_v      = 1'b0;
        upd_multi_v      = 1'b0;
        upd_idx_v        = {IDX_W{1'b0}};

        for (int unsigned idx = 0; idx < BANK_LINES; idx++) begin
            if (valid_q[idx]) begin
                if (inv_all_i ||
                    (inv_context_i      && (!inv_context_by_asid_i || (asid_q[idx] == inv_context_asid_i))) ||
                    (inv_page_i         && (pa_line_q[idx][57:6] == inv_page_ppn_i)) ||
                    (eff_inv_store_c    && (pa_line_q[idx] == store_line_c))    ||
                    (eff_upd_as_inv_c   && (pa_line_q[idx] == upd_line_c))      ||
                    (eff_upd_store_c    && (pa_line_q[idx] == upd_line_c) && !sector_valid_q[idx][upd_sec_c]) ||
                    (eff_inv_amo_c      && (pa_line_q[idx] == amo_line_c))      ||
                    (eff_inv_snoop_c    && (pa_line_q[idx] == snoop_line_c))    ||
                    (eff_inv_cmo_c      && (pa_line_q[idx] == cmo_line_c))      ||
                    (eff_inv_l1_evict_c && (pa_line_q[idx] == l1_evict_line_c)) ||
                    (spec_squash_i      && spec_q[idx])) begin
                    inv_entry_mask_c[idx] = 1'b1;
                end else if (eff_upd_store_c && (pa_line_q[idx] == upd_line_c)) begin
                    upd_cand_v[idx] = 1'b1;
                    if (!upd_seen1_v) begin
                        upd_seen1_v = 1'b1;
                        upd_idx_v   = idx[IDX_W-1:0];
                    end else begin
                        upd_multi_v = 1'b1;
                    end
                end
            end
        end

        if (upd_multi_v) begin
            inv_entry_mask_c = inv_entry_mask_c | upd_cand_v;
            upd_entry_mask_c = {BANK_LINES{1'b0}};
            upd_fire_c       = 1'b0;
            upd_target_idx_c = {IDX_W{1'b0}};
        end else begin
            upd_entry_mask_c = upd_cand_v;
            upd_fire_c       = upd_seen1_v;
            upd_target_idx_c = upd_idx_v;
        end
    end

    // Lookup hit & combinational tag/domain match (0 wait cycles)
    logic [WAYS-1:0]  way_match_c;
    logic             raw_hit_c;
    logic [WAY_W-1:0] hit_way_c;
    logic [IDX_W-1:0] hit_idx_c;
    logic [63:0]      hit_data_c;

    always_comb begin : lookup_comb
        logic             ver_ok_v, dom_ok_v, tag_ok_v;
        logic [IDX_W-1:0] r_idx_v;
        logic [WAY_W-1:0] hw_v;
        logic             found_v;

        ver_ok_v    = 1'b0;
        dom_ok_v    = 1'b0;
        tag_ok_v    = 1'b0;
        r_idx_v     = {IDX_W{1'b0}};
        hw_v        = {WAY_W{1'b0}};
        found_v     = 1'b0;
        way_match_c = {WAYS{1'b0}};

        for (int unsigned w = 0; w < WAYS; w++) begin
            r_idx_v = (WAYS == 1) ? IDX_W'(lk_set_c) : {lk_set_c, w[WAY_W-1:0]};
            if (MUT_STALE_VER) begin
                ver_ok_v = 1'b1;
            end else begin
                ver_ok_v = (line_inst_gen_q[r_idx_v] == lk_line_inst_gen_i) &&
                           (line_ver_q[r_idx_v]      == lk_line_ver_i);
            end
            if (MUT_CROSS_PRIV_HIT || MUT_BANK_NO_DOM) begin
                dom_ok_v = 1'b1;
            end else begin
                dom_ok_v = (hart_id_q[r_idx_v] == lk_hart_id_i) &&
                           (priv_q[r_idx_v]    == lk_priv_i)    &&
                           (virt_q[r_idx_v]    == lk_virt_i)    &&
                           (vmid_q[r_idx_v]    == lk_vmid_i);
            end
            tag_ok_v = valid_q[r_idx_v] &&
                       (lk_bank_c == BANK_ID_VEC) &&
                       (pa_line_q[r_idx_v] == lk_pa_line_c) &&
                       ((sector_valid_q[r_idx_v] & lk_sec_mask_c) == lk_sec_mask_c) &&
                       ver_ok_v && dom_ok_v &&
                       (perm_gen_q[r_idx_v]  == lk_perm_gen_i) &&
                       (asid_q[r_idx_v]      == lk_asid_i) &&
                       (owner_gen_q[r_idx_v] == lk_owner_gen_i);
            way_match_c[w] = tag_ok_v && !lk_cross_64b_c;
            if (!found_v && way_match_c[w]) begin
                found_v = 1'b1;
                hw_v    = w[WAY_W-1:0];
            end
        end

        raw_hit_c = found_v;
        hit_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
        hit_idx_c = (WAYS == 1) ? IDX_W'(lk_set_c) : {lk_set_c, hit_way_c};
    end

    generate
        if (SYNC_DATA_RD) begin : g_sync_data_out
            assign hit_data_c = 64'd0;
        end else begin : g_comb_data_out
            always_comb begin : comb_data_extract
                logic [2:0]   w0, w1;
                logic [127:0] two_words;
                /* verilator lint_off UNUSEDSIGNAL */
                logic [127:0] shifted_words;
                /* verilator lint_on UNUSEDSIGNAL */
                w0            = lk_pa_i[5:3];
                w1            = (w0 == 3'd7) ? 3'd7 : (w0 + 3'd1);
                two_words     = {data_mem_q[hit_idx_c][w1 * 64 +: 64],
                                 data_mem_q[hit_idx_c][w0 * 64 +: 64]};
                shifted_words = two_words >> {lk_pa_i[2:0], 3'b000};
                case (lk_size_i)
                    2'd0:    hit_data_c = {56'd0, shifted_words[7:0]};
                    2'd1:    hit_data_c = {48'd0, shifted_words[15:0]};
                    2'd2:    hit_data_c = {32'd0, shifted_words[31:0]};
                    default: hit_data_c = shifted_words[63:0];
                endcase
            end
        end
    endgenerate

    logic lk_inv_blocked_c;
    assign lk_inv_blocked_c   = inv_any_lk_c || inv_entry_mask_c[hit_idx_c];
    assign lk_hit_o           = lk_valid_i && raw_hit_c && !lk_inv_blocked_c;
    assign lk_fallback_o      = lk_valid_i && !lk_hit_o;
    assign lk_raw_hit_o       = raw_hit_c;
    assign lk_inv_blocked_o   = lk_inv_blocked_c;
    assign lk_hit_way_o       = hit_way_c[0];
    assign lk_hit_sec_valid_o = lk_hit_o ? sector_valid_q[hit_idx_c] : 4'b0000;
    assign lk_data_o          = (!SYNC_DATA_RD && lk_hit_o) ? hit_data_c : 64'd0;
    assign lk_rline_q_o       = sram_rline_q;

    // Fill victim selection & security gating.
    // Strict single write port: mandatory `upd_fire_c` takes priority over advisory fill.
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

        dom_match_v     = {WAYS{1'b0}};
        merge_raw_v     = {WAYS{1'b0}};
        fill_merge_c    = {WAYS{1'b0}};
        same_page_v     = {WAYS{1'b0}};
        way_free_v      = {WAYS{1'b0}};
        way_pin_v       = {WAYS{1'b0}};
        way_spblk_v     = {WAYS{1'b0}};
        way_evict_v     = {WAYS{1'b0}};
        spec_conflict_v = 1'b0;
        merge_found_v   = 1'b0;
        free_found_v    = 1'b0;
        sp_found_v      = 1'b0;
        ev_found_v      = 1'b0;
        sp_spec_found_v = 1'b0;
        merge_w_v       = {WAY_W{1'b0}};
        free_w_v        = {WAY_W{1'b0}};
        sp_w_v          = {WAY_W{1'b0}};
        ev_w_v          = {WAY_W{1'b0}};
        sp_spec_w_v     = {WAY_W{1'b0}};
        vict_w_v        = (WAYS == 2) ? WAY_W'(plru_q[fill_set_c]) : rr_q[fill_set_c];
        alt2_v          = WAY_W'(~plru_q[fill_set_c]);
        sp_cnt_v        = {LPP_CNT_W{1'b0}};
        f_idx_v         = {IDX_W{1'b0}};
        r_idx_v         = {IDX_W{1'b0}};

        fill_base_ok_c = fill_valid_i && (fill_bank_c == BANK_ID_VEC) &&
                         fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
                         (fill_sector_mask_i != 4'b0000) &&
                         !inv_any_fill_c && !upd_fire_c;

        for (int unsigned w = 0; w < WAYS; w++) begin
            f_idx_v = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, w[WAY_W-1:0]};
            r_idx_v = (WAYS == 1) ? IDX_W'(lk_set_c)   : {lk_set_c,   w[WAY_W-1:0]};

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
            way_pin_v[w]   = (!MUT_IGNORE_PIN && lk_valid_i && lk_pin_i && !inv_any_lk_c &&
                              !inv_entry_mask_c[r_idx_v] && way_match_c[w] && (lk_set_c == fill_set_c));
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
        fill_way_c          = {WAY_W{1'b0}};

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
    assign fill_rejected_o   = fill_valid_i && (fill_bank_c == BANK_ID_VEC) && !fill_ok_c;
    assign evict_valid_o     = fill_evicts_c;
    assign evict_pa_line_o   = fill_evicts_c ? pa_line_q[fill_target_idx_c] : 58'd0;
    assign evict_inst_gen_o  = fill_evicts_c ? line_inst_gen_q[fill_target_idx_c] : 16'd0;
    assign evict_ppn_o       = fill_evicts_c ? pa_line_q[fill_target_idx_c][57:6] : 52'd0;
    assign evict_refused_o   = fill_base_ok_c && fill_refuse_evict_c;

    // -------------------------------------------------------------------------
    // Single-Port SRAM Write Arbitration: upd_fire_c > fill_ok_c > scrub_fire_c
    // -------------------------------------------------------------------------
    logic [BANK_LINES-1:0] scrub_cand_c;
    logic                  scrub_any_c, scrub_fire_c;
    logic [IDX_W-1:0]      scrub_idx_c;

    assign scrub_cand_c = (scrub_pend_q & ~valid_q) | inv_entry_mask_c;

    always_comb begin : scrub_pick_comb
        scrub_any_c = 1'b0;
        scrub_idx_c = {IDX_W{1'b0}};
        for (int unsigned idx = 0; idx < BANK_LINES; idx++) begin
            if (!scrub_any_c && scrub_cand_c[idx]) begin
                scrub_any_c = 1'b1;
                scrub_idx_c = idx[IDX_W-1:0];
            end
        end
        scrub_fire_c = !MUT_NO_SCRUB && scrub_any_c && !upd_fire_c && !fill_ok_c;
    end

    logic             sram_wr_en_c;
    logic [IDX_W-1:0] sram_wr_addr_c;
    logic [511:0]     sram_wdata_c;
    logic [63:0]      sram_wbe_c;
    logic [7:0]       upd_wstrb_eff_c;

    assign upd_wstrb_eff_c = MUT_ST_UPD_WRONG_BYTE ? 8'hFF : upd_store_wstrb_i;

    always_comb begin : sram_wr_mux_comb
        sram_wr_en_c   = 1'b0;
        sram_wr_addr_c = {IDX_W{1'b0}};
        sram_wdata_c   = 512'd0;
        sram_wbe_c     = 64'd0;

        if (upd_fire_c) begin
            sram_wr_en_c   = 1'b1;
            sram_wr_addr_c = upd_target_idx_c;
            sram_wdata_c[upd_word_c * 64 +: 64] = upd_store_wdata_i;
            sram_wbe_c[upd_word_c * 8 +: 8]     = upd_wstrb_eff_c;
        end else if (fill_ok_c) begin
            sram_wr_en_c   = 1'b1;
            sram_wr_addr_c = fill_target_idx_c;
            for (int unsigned sec = 0; sec < 4; sec++) begin
                if (fill_sector_mask_i[sec]) begin
                    sram_wdata_c[sec * 128 +: 128] = fill_data_i[sec * 128 +: 128];
                    sram_wbe_c[sec * 16 +: 16]     = 16'hFFFF;
                end else if (!(|fill_merge_c) && !MUT_NO_SCRUB) begin
                    sram_wdata_c[sec * 128 +: 128] = 128'd0;
                    sram_wbe_c[sec * 16 +: 16]     = 16'hFFFF;
                end
            end
        end else if (scrub_fire_c) begin
            sram_wr_en_c   = 1'b1;
            sram_wr_addr_c = scrub_idx_c;
            sram_wdata_c   = 512'd0;
            sram_wbe_c     = 64'hFFFF_FFFF_FFFF_FFFF;
        end
    end

    // -------------------------------------------------------------------------
    // Dedicated Unreset Bulk 1R1W SRAM & Metadata Block (NO if (rst_i)!)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : sram_unreset_ff
        // 1. Synchronous 1R read port
        if (lk_hit_o) begin
            sram_rline_q <= data_mem_q[hit_idx_c];
        end

        // 2. Synchronous 1W byte-enabled write port on data SRAM
        if (sram_wr_en_c) begin
            for (int unsigned b = 0; b < 64; b++) begin
                if (sram_wbe_c[b]) begin
                    data_mem_q[sram_wr_addr_c][b * 8 +: 8] <= sram_wdata_c[b * 8 +: 8];
                end
            end
        end

        // 3. Tag & domain metadata writes (1W: fill or scrub)
        if (fill_ok_c) begin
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
        end else if (scrub_fire_c) begin
            pa_line_q[scrub_idx_c]       <= 58'd0;
            line_inst_gen_q[scrub_idx_c] <= 16'd0;
            line_ver_q[scrub_idx_c]      <= 16'd0;
            perm_gen_q[scrub_idx_c]      <= 16'd0;
            asid_q[scrub_idx_c]          <= 16'd0;
            owner_gen_q[scrub_idx_c]     <= 16'd0;
            hart_id_q[scrub_idx_c]       <= 2'd0;
            priv_q[scrub_idx_c]          <= 2'd0;
            virt_q[scrub_idx_c]          <= 1'b0;
            vmid_q[scrub_idx_c]          <= 14'd0;
        end
    end

    // -------------------------------------------------------------------------
    // Compact Resettable Control State
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ctrl_reset_ff
        if (rst_i) begin
            valid_q      <= {BANK_LINES{1'b0}};
            spec_q       <= {BANK_LINES{1'b0}};
            scrub_pend_q <= {BANK_LINES{1'b0}};
            sram_clean_q <= {BANK_LINES{1'b0}};
            plru_q       <= {BANK_SETS{1'b0}};
            for (int unsigned s = 0; s < BANK_SETS; s++) begin
                rr_q[s] <= {WAY_W{1'b0}};
            end
            for (int unsigned idx = 0; idx < BANK_LINES; idx++) begin
                sector_valid_q[idx] <= 4'b0000;
            end
        end else begin
            // Invalidation clears validity immediately and schedules zero-scrub
            for (int unsigned idx = 0; idx < BANK_LINES; idx++) begin
                if (inv_entry_mask_c[idx]) begin
                    valid_q[idx]        <= 1'b0;
                    sector_valid_q[idx] <= 4'b0000;
                    spec_q[idx]         <= 1'b0;
                    if (!MUT_NO_SCRUB) begin
                        scrub_pend_q[idx] <= 1'b1;
                    end
                end
            end

            // Background / inline single-port zero-scrub completion
            if (scrub_fire_c) begin
                scrub_pend_q[scrub_idx_c] <= 1'b0;
                sram_clean_q[scrub_idx_c] <= 1'b1;
            end

            // Replacement & non-speculative ROB-head promotion
            if (lk_hit_o) begin
                plru_q[lk_set_c] <= ~hit_way_c[0];
                if (WAYS > 2) begin
                    rr_q[lk_set_c] <= (hit_way_c == WAY_W'(WAYS - 1))
                                      ? {WAY_W{1'b0}} : (hit_way_c + WAY_W'(1));
                end
                if (lk_pin_i && !inv_entry_mask_c[hit_idx_c] &&
                    !(fill_ok_c && (fill_target_idx_c == hit_idx_c))) begin
                    spec_q[hit_idx_c] <= 1'b0;
                end
            end

            // Fill install overrides any pending scrub on that exact slot
            if (fill_ok_c) begin
                valid_q[fill_target_idx_c]      <= 1'b1;
                spec_q[fill_target_idx_c]       <= fill_spec_i;
                scrub_pend_q[fill_target_idx_c] <= 1'b0;
                sram_clean_q[fill_target_idx_c] <= 1'b0;
                plru_q[fill_set_c]              <= ~fill_way_c[0];
                if (WAYS > 2) begin
                    rr_q[fill_set_c] <= (fill_way_c == WAY_W'(WAYS - 1))
                                        ? {WAY_W{1'b0}} : (fill_way_c + WAY_W'(1));
                end
                if (|fill_merge_c) begin
                    sector_valid_q[fill_target_idx_c] <= sector_valid_q[fill_target_idx_c] | fill_sector_mask_i;
                end else begin
                    sector_valid_q[fill_target_idx_c] <= fill_sector_mask_i;
                end
            end
        end
    end

    // Debug & event pulses
    logic [IDX_W-1:0] dbg_idx_c;
    assign dbg_idx_c           = (WAYS == 1) ? IDX_W'(dbg_set_i[BSET_W-1:0])
                                             : {dbg_set_i[BSET_W-1:0], dbg_way_i[WAY_W-1:0]};
    assign dbg_valid_o         = valid_q[dbg_idx_c];
    assign dbg_pa_line_o       = pa_line_q[dbg_idx_c];
    assign dbg_sector_valid_o  = sector_valid_q[dbg_idx_c];
    assign dbg_line_inst_gen_o = line_inst_gen_q[dbg_idx_c];
    assign dbg_line_ver_o      = line_ver_q[dbg_idx_c];
    assign dbg_data_w0_o       = data_mem_q[dbg_idx_c][63:0];
    assign dbg_spec_o          = spec_q[dbg_idx_c];
    assign dbg_scrub_pend_o    = scrub_pend_q[dbg_idx_c];

    assign ev_fill_o           = fill_ok_c;
    assign ev_fill_refused_o   = fill_rejected_o;
    assign ev_inv_o            = |inv_entry_mask_c;
    assign ev_scrub_o          = scrub_fire_c ||
                                 (!MUT_NO_SCRUB && fill_ok_c && !(|fill_merge_c) && (fill_sector_mask_i != 4'b1111));
    assign ev_evict_refused_o  = evict_refused_o;

`ifdef FORMAL
    (* anyconst *) logic [BSET_W-1:0] f_sym_bset;
    (* anyconst *) logic [1:0]        f_sym_sec;
    (* anyconst *) logic [2:0]        f_sym_byte;
    logic f_past_valid_q = 1'b0;
    always_ff @(posedge clk_i) begin
        f_past_valid_q <= 1'b1;
    end

    wire f_lk_inv_match_w =
        inv_all_i ||
        (inv_context_i      && (!inv_context_by_asid_i || (lk_asid_i == inv_context_asid_i))) ||
        (inv_page_i         && (lk_ppn_c == inv_page_ppn_i)) ||
        (inv_store_i        && (store_bank_c    == BANK_ID_VEC) && (store_line_c    == lk_pa_line_c)) ||
        (upd_store_i        && (upd_bank_c      == BANK_ID_VEC) && (upd_line_c      == lk_pa_line_c)) ||
        (inv_amo_i          && (amo_bank_c      == BANK_ID_VEC) && (amo_line_c      == lk_pa_line_c)) ||
        (inv_snoop_i        && (snoop_bank_c    == BANK_ID_VEC) && (snoop_line_c    == lk_pa_line_c)) ||
        (inv_cmo_i          && (cmo_bank_c      == BANK_ID_VEC) && (cmo_line_c      == lk_pa_line_c)) ||
        (inv_l1_evict_i     && (l1_evict_bank_c == BANK_ID_VEC) && (l1_evict_line_c == lk_pa_line_c));

    wire f_fill_inv_match_w =
        inv_all_i ||
        (inv_context_i      && (!inv_context_by_asid_i || (fill_asid_i == inv_context_asid_i))) ||
        (inv_page_i         && (fill_ppn_c == inv_page_ppn_i)) ||
        (inv_store_i        && (store_bank_c    == BANK_ID_VEC) && (store_line_c    == fill_pa_line_c)) ||
        (upd_store_i        && (upd_bank_c      == BANK_ID_VEC) && (upd_line_c      == fill_pa_line_c)) ||
        (inv_amo_i          && (amo_bank_c      == BANK_ID_VEC) && (amo_line_c      == fill_pa_line_c)) ||
        (inv_snoop_i        && (snoop_bank_c    == BANK_ID_VEC) && (snoop_line_c    == fill_pa_line_c)) ||
        (inv_cmo_i          && (cmo_bank_c      == BANK_ID_VEC) && (cmo_line_c      == fill_pa_line_c)) ||
        (inv_l1_evict_i     && (l1_evict_bank_c == BANK_ID_VEC) && (l1_evict_line_c == fill_pa_line_c)) ||
        (spec_squash_i      && fill_spec_i);

    always @(posedge clk_i) begin : formal_bank_invariants
        if (BANK_SETS <= 1) begin
            assume(f_sym_bset == {BSET_W{1'b0}});
        end
        if (f_past_valid_q && !rst_i && page_mode_i) begin
            // Same-cycle coherency override on lookup & fill
            if (lk_valid_i && (lk_set_c == f_sym_bset) && (lk_bank_c == BANK_ID_VEC) && f_lk_inv_match_w) begin
                assert(!lk_hit_o);
            end
            if ((fill_set_c == f_sym_bset) && (fill_bank_c == BANK_ID_VEC) && f_fill_inv_match_w) begin
                assert(!fill_installed_o);
            end
            // Pinned lookup hit is never selected as eviction target
            if (lk_valid_i && lk_pin_i && lk_hit_o) begin
                assert(!evict_valid_o || (fill_target_idx_c != hit_idx_c));
            end
            // Read-path zero output on miss
            if (!lk_hit_o) begin
                assert(lk_data_o == 64'd0);
            end
        end
    end

    genvar f_w;
    generate
        for (f_w = 0; f_w < WAYS; f_w = f_w + 1) begin : g_formal_bank_way
            wire [IDX_W-1:0] f_idx_w = (WAYS == 1) ? IDX_W'(f_sym_bset) : {f_sym_bset, f_w[WAY_W-1:0]};
            always @(posedge clk_i) begin : formal_bank_way_props
                if (f_past_valid_q && !rst_i && page_mode_i) begin
                    // 1. Clean-scrubbed SRAM entries hold strictly zero data & metadata
                    if (sram_clean_q[f_idx_w]) begin
                        assert(!valid_q[f_idx_w]);
                        assert(!scrub_pend_q[f_idx_w]);
                        assert(sector_valid_q[f_idx_w] == 4'd0);
                        assert(pa_line_q[f_idx_w]      == 58'd0);
                        assert(asid_q[f_idx_w]         == 16'd0);
                        assert(priv_q[f_idx_w]         == 2'd0);
                        assert(data_mem_q[f_idx_w][f_sym_sec * 128 +: 128] == 128'd0);
                    end
                    if (!valid_q[f_idx_w]) begin
                        assert(sector_valid_q[f_idx_w] == 4'd0);
                        assert(!spec_q[f_idx_w]);
                    end else begin
                        assert(!scrub_pend_q[f_idx_w]);
                        assert(!sram_clean_q[f_idx_w]);
                    end

                    // 2. Unpopulated sectors on valid entries are physically zeroed
                    if (valid_q[f_idx_w] && !sector_valid_q[f_idx_w][f_sym_sec]) begin
                        assert(data_mem_q[f_idx_w][f_sym_sec * 128 +: 128] == 128'd0);
                    end

                    // 3. Bank placement invariant: XOR bank hash == BANK_ID
                    if (valid_q[f_idx_w]) begin
                        if (BANK_W == 2) begin
                            assert((pa_line_q[f_idx_w][1:0] ^ pa_line_q[f_idx_w][3:2] ^
                                    pa_line_q[f_idx_w][5:4] ^ pa_line_q[f_idx_w][7:6]) == BANK_ID_VEC);
                        end else begin
                            assert((pa_line_q[f_idx_w][0] ^ pa_line_q[f_idx_w][6]) == BANK_ID_VEC);
                        end
                    end

                    // 4. No cross-domain or stale-version lookup hit
                    if (lk_hit_o && (hit_idx_c == f_idx_w)) begin
                        assert(valid_q[f_idx_w]);
                        assert(pa_line_q[f_idx_w]       == lk_pa_line_c);
                        assert(hart_id_q[f_idx_w]       == lk_hart_id_i);
                        assert(priv_q[f_idx_w]          == lk_priv_i);
                        assert(virt_q[f_idx_w]          == lk_virt_i);
                        assert(vmid_q[f_idx_w]          == lk_vmid_i);
                        assert(asid_q[f_idx_w]          == lk_asid_i);
                        assert(perm_gen_q[f_idx_w]      == lk_perm_gen_i);
                        assert(owner_gen_q[f_idx_w]     == lk_owner_gen_i);
                        assert(line_inst_gen_q[f_idx_w] == lk_line_inst_gen_i);
                        assert(line_ver_q[f_idx_w]      == lk_line_ver_i);
                    end

                    // 5. Speculative fills never evict or mutate committed entries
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
                        assert(pa_line_q[f_idx_w]      == $past(pa_line_q[f_idx_w]));
                        assert(sector_valid_q[f_idx_w] == $past(sector_valid_q[f_idx_w]));
                        assert(data_mem_q[f_idx_w][f_sym_sec * 128 +: 128] ==
                               $past(data_mem_q[f_idx_w][f_sym_sec * 128 +: 128]));
                    end

                    // 6. Pinned lookup hit survives next clock intact
                    if (!$past(rst_i) &&
                        $past(lk_valid_i && lk_pin_i && lk_hit_o) &&
                        ($past(hit_idx_c) == f_idx_w)) begin
                        assert(valid_q[f_idx_w]);
                        assert(pa_line_q[f_idx_w] == $past(pa_line_q[f_idx_w]));
                        assert(asid_q[f_idx_w]    == $past(asid_q[f_idx_w]));
                        assert(priv_q[f_idx_w]    == $past(priv_q[f_idx_w]));
                    end

                    // 7. Invalidation clears validity & schedules/completes zero-scrub;
                    //    external snoop ALWAYS invalidates even when upd_store_i & st_upd_en_i are high
                    if (!$past(rst_i) &&
                        $past(inv_entry_mask_c[f_idx_w]) &&
                        !($past(fill_ok_c) && ($past(fill_target_idx_c) == f_idx_w))) begin
                        assert(!valid_q[f_idx_w]);
                        assert(scrub_pend_q[f_idx_w] || sram_clean_q[f_idx_w]);
                    end
                    if (!$past(rst_i) &&
                        $past(valid_q[f_idx_w]) &&
                        $past(inv_snoop_i) &&
                        ($past(snoop_bank_c) == BANK_ID_VEC) &&
                        ($past(pa_line_q[f_idx_w]) == $past(snoop_line_c)) &&
                        !($past(fill_ok_c) && ($past(fill_target_idx_c) == f_idx_w))) begin
                        assert(!valid_q[f_idx_w]);
                    end

                    // 8. Byte-exact store-update-on-hit (enabled bytes updated, disabled bytes preserved!)
                    if (!$past(rst_i) &&
                        $past(upd_entry_mask_c[f_idx_w]) &&
                        !$past(inv_entry_mask_c[f_idx_w]) &&
                        !($past(fill_ok_c) && ($past(fill_target_idx_c) == f_idx_w))) begin
                        assert(valid_q[f_idx_w]);
                        if ($past(upd_store_wstrb_i[f_sym_byte])) begin
                            assert(data_mem_q[f_idx_w][($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                   $past(upd_store_wdata_i[f_sym_byte * 8 +: 8]));
                        end else begin
                            assert(data_mem_q[f_idx_w][($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                   $past(data_mem_q[f_idx_w][(upd_word_c * 64) + (f_sym_byte * 8) +: 8]));
                        end
                    end

                    // 9. When st_upd_en_i == 0, upd_store_i MUST strictly invalidate
                    if (!$past(rst_i) &&
                        $past(valid_q[f_idx_w]) &&
                        $past(upd_store_i) && !$past(st_upd_en_i) &&
                        ($past(upd_bank_c) == BANK_ID_VEC) &&
                        ($past(pa_line_q[f_idx_w]) == $past(upd_line_c)) &&
                        !($past(fill_ok_c) && ($past(fill_target_idx_c) == f_idx_w))) begin
                        assert(!valid_q[f_idx_w]);
                    end
                end
            end
        end
    endgenerate
`endif

endmodule

`default_nettype wire
