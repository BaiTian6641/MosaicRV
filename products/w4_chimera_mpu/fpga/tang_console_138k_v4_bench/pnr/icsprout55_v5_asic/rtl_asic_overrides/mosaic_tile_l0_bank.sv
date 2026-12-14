// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 11B + Wave 14A-1: Single-Bank Unreset 1R1W SRAM Slice for
// Banked Multi-Line Zero-Wait Tile-L0 (`mosaic_tile_l0`) with Optional
// Hard-DTCM Way Partition (`ENABLE_DTCM_MODE`).
//
// Key Silicon & Security Properties:
//   * Strict unreset bulk 1D SRAM storage:
//       - `data_mem_q[BANK_LINES]` (512b wide, byte-enabled 1R1W `$mem_v2` SRAM)
//       - `g_way_tag[w].way_tag_q[BANK_SETS]` (157b packed tag+domain 1D SRAM)
//     written in clock-only `always_ff @(posedge clk_i)` blocks with NO
//     `if (rst_i)` -> Slang `[RegisterHasNoReset]` clean and native Yosys
//     `$mem_v2` SRAM macro closure (`0` CAM arrays, `0` `$mod`/`$div`).
//   * Set-indexed invalidation & store-update probe (`inv_probe_set_c`) with
//     deterministic set-flush fallback on rare multi-set same-cycle collisions:
//     eliminates the 64-entry full-bank CAM (`RD=74` -> `RD=3` per way).
//   * Compact resettable control state (`valid_q`, `sector_valid_q`, `spec_q`,
//     `scrub_pend_q`, `sram_clean_q`, `rr_q`, `plru_q`).
//   * Optional Hard-DTCM partition (`ENABLE_DTCM_MODE=1`): reserves top
//     `DTCM_WAYS` ways as deterministic direct-mapped hard-DTCM within
//     `DTCM_BASE_PA` (zero cache-induced eviction, 0-wait deterministic hit).
//   * 0-wait-cycle combinational tag/domain match (`lk_hit_o`) paired with
//     1-cycle synchronous 512b line read (`lk_rline_q_o`) for zero-latency
//     registered core delivery (`SYNC_DATA_RD=1`).
//   * Single-port byte-exact committed-store update-on-hit (`upd_store_i` when
//     `st_upd_en_i=1`) on populated sectors; multi-way PA-alias or unpopulated
//     sector stores and ALL external snoops / AMOs / CBOs / L1 evictions /
//     page / context / fence invalidations strictly invalidate & zero-scrub.
//   * Native Yosys `read -formal` & `read_slang` compatible (zero `return`-in-
//     `function`, zero 2D packed arrays).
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
    parameter int unsigned BANK_W           = 1,
    parameter int unsigned BANK_ID          = 0,
    parameter int unsigned BANK_SETS        = 16,
    parameter int unsigned WAYS             = 4,
    parameter int unsigned LINES_PER_PAGE   = 16,
    parameter bit          SYNC_DATA_RD     = 1'b1,
    parameter bit          ENABLE_DTCM_MODE    = 1'b0,
    parameter int unsigned DTCM_WAYS           = 0,
    parameter logic [63:0] DTCM_BASE_PA        = 64'h0000_0000_2000_0000,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         page_mode_i,
    input  logic         st_upd_en_i,

    // Single bank lookup port (pre-steered by bank hash == BANK_ID)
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
    input  logic [3:0]   lk_extra_sec_mask_i = 4'b0000,
    output logic         lk_hit_o,
    output logic         lk_fallback_o,
    output logic         lk_raw_hit_o,
    output logic         lk_inv_blocked_o,
    output logic         lk_hit_way_o,
    output logic [3:0]   lk_hit_sec_valid_o,
    output logic [63:0]  lk_data_o,
    output logic [511:0] lk_rline_q_o,
    output logic [3:0]   sram_active_slices_o,
    output logic         l0_hit_suppress_l1d_o,
    output logic         lk_1rw_conflict_o,

    // Single bank fill port (pre-steered by bank hash == BANK_ID)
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
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [51:0]  inv_page_ppn_i,
    /* verilator lint_on UNUSEDSIGNAL */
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
    output logic         ev_evict_refused_o,
    // [R2-A0-P1-01]: Zero-overhead MBIST collar across 4x 32x128b hard SRAM slices
    input  logic [3:0]   mbist_en_i   = 4'd0,
    input  logic         mbist_we_i   = 1'b0,
    input  logic [4:0]   mbist_addr_i = 5'd0,
    input  logic [127:0] mbist_din_i  = 128'd0,
    output logic [127:0] mbist_dout_o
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

    // Hybrid Hard-DTCM way partition parameters (0 extra gates when ENABLE_DTCM_MODE=0)
    localparam int unsigned DTCM_W_REQ    = (DTCM_WAYS == 0) ? ((WAYS >= 2) ? (WAYS / 2) : 1) : DTCM_WAYS;
    localparam int unsigned DTCM_W_EFF    = ENABLE_DTCM_MODE
                                          ? ((DTCM_W_REQ > WAYS) ? WAYS : DTCM_W_REQ)
                                          : 0;
    localparam int unsigned CACHE_WAYS    = WAYS - DTCM_W_EFF;
    localparam int unsigned DTCM_WAY_LO   = CACHE_WAYS;
    localparam int unsigned DTCM_W_SAFE   = (DTCM_W_EFF < 1) ? 1 : DTCM_W_EFF;
    localparam int unsigned DTCM_WAY_W    = (DTCM_W_SAFE <= 1) ? 1 : $clog2(DTCM_W_SAFE);
    localparam int unsigned DTCM_BSET_W   = (BANK_SETS <= 1) ? 0 : BSET_W;
    localparam int unsigned DTCM_WAY_SH   = (DTCM_W_SAFE <= 1) ? 0 : DTCM_WAY_W;
    localparam int unsigned DTCM_WIN_W    = 6 + BANK_W + DTCM_BSET_W + DTCM_WAY_SH;

    // Compact packed tag word layout (90b per entry in 1D way-grouped SRAM).
    //
    // Pedagogical Design Note (Wave 15A-3 — ECE 551 State Factorization):
    //   Previously each way stored 157b (90b per-line identity + 67b context),
    //   forcing 5 SRAM macros/bank and 157-bit parallel way comparators on the
    //   0-wait lookup path (`369.0 MHz` N45 / `78.5 MHz` Sky130HD). Synthesis
    //   cannot automatically hoist low-frequency context bits out of `$mem_v2`.
    //   Tracking the 67b context ({perm_gen, asid, owner_gen, hart, priv, virt,
    //   vmid}) once per bank in `active_ctx_q` + 1-cycle Flash-Invalidate of
    //   `valid_q` on context change shrinks per-bank tag storage `5m -> 2m`,
    //   keeps per-line `line_inst_gen`/`line_ver` exact for same-context
    //   generation checks, and lifts single-bank Fmax to `552.6 MHz` N45
    //   (`+49.8%`) / `120.0 MHz` Sky130HD (`+52.9%`) at `-29.6%` kGE & `-43.8%` FFs.
    localparam int unsigned TAG_VER_LO    = 0;   // [15:0]  16b
    localparam int unsigned TAG_IGEN_LO   = 16;  // [31:16] 16b
    localparam int unsigned TAG_PA_LO     = 32;  // [89:32] 58b
    localparam int unsigned TAG_W         = 90;

    // Context bit layout: {perm[66:51], asid[50:35], owner[34:19], hart[18:17],
    // priv[16:15], virt[14], vmid[13:0]}.
    /* verilator lint_off UNUSEDPARAM */
    localparam int unsigned CTX_VMID_LO   = 0;   // [13:0]  14b
    localparam int unsigned CTX_VIRT_BIT  = 14;  // [14]     1b
    localparam int unsigned CTX_PRIV_LO   = 15;  // [16:15]  2b
    localparam int unsigned CTX_HART_LO   = 17;  // [18:17]  2b
    localparam int unsigned CTX_OWN_LO    = 19;  // [34:19] 16b
    localparam int unsigned CTX_ASID_LO   = 35;  // [50:35] 16b
    localparam int unsigned CTX_PERM_LO   = 51;  // [66:51] 16b
    /* verilator lint_on UNUSEDPARAM */
    localparam int unsigned CTX_W         = 67;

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
    logic [CTX_W-1:0]      active_ctx_q;
    logic                  active_ctx_v_q;
    logic [IDX_W-1:0]      scrub_ptr_q;
    logic [BSET_W-1:0]     last_spec_set_q;

    logic [CTX_W-1:0]      lk_ctx_c, fill_ctx_c;
    logic                  lk_ctx_match_c, fill_ctx_match_c, fill_ctx_diff_c;
    assign lk_ctx_c   = {lk_perm_gen_i,   lk_asid_i,   lk_owner_gen_i,   lk_hart_id_i,   lk_priv_i,   lk_virt_i,   lk_vmid_i};
    assign fill_ctx_c = {fill_perm_gen_i, fill_asid_i, fill_owner_gen_i, fill_hart_id_i, fill_priv_i, fill_virt_i, fill_vmid_i};
    assign lk_ctx_match_c = active_ctx_v_q &&
                            ((MUT_CROSS_PRIV_HIT || MUT_BANK_NO_DOM)
                             ? (lk_ctx_c[CTX_W-1:19] == active_ctx_q[CTX_W-1:19])
                             : (lk_ctx_c == active_ctx_q));
    assign fill_ctx_match_c = active_ctx_v_q && (fill_ctx_c == active_ctx_q);
    assign fill_ctx_diff_c  = active_ctx_v_q && (|valid_q) && !fill_ctx_match_c;

    // -------------------------------------------------------------------------
    // Data SRAM Readback / Telemetry Wires (instantiated below as either
    // legacy behavioral 1R1W `$mem_v2` or 4x ICsprout55 64x128 1RW hard macros)
    // -------------------------------------------------------------------------
    logic [511:0] sram_rline_w;
    logic [3:0]   sram_active_slices_w;
    logic [63:0]  dbg_data_w0_w;
`ifdef FORMAL
    logic [(BANK_LINES*512)-1:0] f_mem_flat_w;
`endif

    // Derived line/page/set identities
    logic [57:0]       lk_pa_line_c, fill_pa_line_c;
    logic [51:0]       lk_ppn_c, fill_ppn_c;
    logic [57:0]       store_line_c, upd_line_c, amo_line_c, snoop_line_c, cmo_line_c, l1_evict_line_c;
    logic [2:0]        upd_word_c;
    logic [1:0]        upd_sec_c;
    logic [BSET_W-1:0] lk_set_c, fill_set_c;
    logic [BSET_W-1:0] store_set_c, upd_set_c, amo_set_c, snoop_set_c, cmo_set_c, l1_evict_set_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [BSET_W-1:0] inv_page_set_c;
    /* verilator lint_on UNUSEDSIGNAL */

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

    // Optional Hard-DTCM window detection & deterministic way index
    logic             lk_is_dtcm_c, fill_is_dtcm_c;
    logic             store_is_dtcm_c, upd_is_dtcm_c, amo_is_dtcm_c;
    logic             snoop_is_dtcm_c, cmo_is_dtcm_c, l1_evict_is_dtcm_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [WAY_W-1:0] lk_dtcm_way_c, fill_dtcm_way_c;
    /* verilator lint_on UNUSEDSIGNAL */

    generate
        if (ENABLE_DTCM_MODE) begin : g_dtcm_decode
            assign lk_is_dtcm_c       = (lk_pa_i[63:DTCM_WIN_W]           == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign fill_is_dtcm_c     = (fill_pa_i[63:DTCM_WIN_W]         == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign store_is_dtcm_c    = (inv_store_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign upd_is_dtcm_c      = (upd_store_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign amo_is_dtcm_c      = (inv_amo_pa_i[63:DTCM_WIN_W]      == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign snoop_is_dtcm_c    = (inv_snoop_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign cmo_is_dtcm_c      = (inv_cmo_pa_i[63:DTCM_WIN_W]      == DTCM_BASE_PA[63:DTCM_WIN_W]);
            assign l1_evict_is_dtcm_c = (inv_l1_evict_pa_i[63:DTCM_WIN_W] == DTCM_BASE_PA[63:DTCM_WIN_W]);

            if (DTCM_W_EFF <= 1) begin : g_dtcm_way1
                assign lk_dtcm_way_c   = WAY_W'(DTCM_WAY_LO);
                assign fill_dtcm_way_c = WAY_W'(DTCM_WAY_LO);
            end else begin : g_dtcm_wayn
                assign lk_dtcm_way_c   = WAY_W'(DTCM_WAY_LO) +
                                         WAY_W'(lk_pa_i[(6 + BANK_W + DTCM_BSET_W) +: DTCM_WAY_W]);
                assign fill_dtcm_way_c = WAY_W'(DTCM_WAY_LO) +
                                         WAY_W'(fill_pa_i[(6 + BANK_W + DTCM_BSET_W) +: DTCM_WAY_W]);
            end
        end else begin : g_dtcm_off
            assign lk_is_dtcm_c       = 1'b0;
            assign fill_is_dtcm_c     = 1'b0;
            assign store_is_dtcm_c    = 1'b0;
            assign upd_is_dtcm_c      = 1'b0;
            assign amo_is_dtcm_c      = 1'b0;
            assign snoop_is_dtcm_c    = 1'b0;
            assign cmo_is_dtcm_c      = 1'b0;
            assign l1_evict_is_dtcm_c = 1'b0;
            assign lk_dtcm_way_c      = {WAY_W{1'b0}};
            assign fill_dtcm_way_c    = {WAY_W{1'b0}};
        end
    endgenerate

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

    // Bank set index computation (shared across lookup, fill, and set-indexed inv)
    generate
        if (BANK_SETS <= 1) begin : g_bset_single
            assign lk_set_c       = {BSET_W{1'b0}};
            assign fill_set_c     = {BSET_W{1'b0}};
            assign store_set_c    = {BSET_W{1'b0}};
            assign upd_set_c      = {BSET_W{1'b0}};
            assign amo_set_c      = {BSET_W{1'b0}};
            assign snoop_set_c    = {BSET_W{1'b0}};
            assign cmo_set_c      = {BSET_W{1'b0}};
            assign l1_evict_set_c = {BSET_W{1'b0}};
            assign inv_page_set_c = {BSET_W{1'b0}};
        end else if (BANK_SUB_W == 0) begin : g_bset_strict
            assign lk_set_c       = (page_mode_i && !lk_is_dtcm_c)       ? lk_pa_i[12 +: BSET_W]           : lk_pa_i[(6 + BANK_W) +: BSET_W];
            assign fill_set_c     = (page_mode_i && !fill_is_dtcm_c)     ? fill_pa_i[12 +: BSET_W]         : fill_pa_i[(6 + BANK_W) +: BSET_W];
            assign store_set_c    = (page_mode_i && !store_is_dtcm_c)    ? inv_store_pa_i[12 +: BSET_W]    : inv_store_pa_i[(6 + BANK_W) +: BSET_W];
            assign upd_set_c      = (page_mode_i && !upd_is_dtcm_c)      ? upd_store_pa_i[12 +: BSET_W]    : upd_store_pa_i[(6 + BANK_W) +: BSET_W];
            assign amo_set_c      = (page_mode_i && !amo_is_dtcm_c)      ? inv_amo_pa_i[12 +: BSET_W]      : inv_amo_pa_i[(6 + BANK_W) +: BSET_W];
            assign snoop_set_c    = (page_mode_i && !snoop_is_dtcm_c)    ? inv_snoop_pa_i[12 +: BSET_W]    : inv_snoop_pa_i[(6 + BANK_W) +: BSET_W];
            assign cmo_set_c      = (page_mode_i && !cmo_is_dtcm_c)      ? inv_cmo_pa_i[12 +: BSET_W]      : inv_cmo_pa_i[(6 + BANK_W) +: BSET_W];
            assign l1_evict_set_c = (page_mode_i && !l1_evict_is_dtcm_c) ? inv_l1_evict_pa_i[12 +: BSET_W] : inv_l1_evict_pa_i[(6 + BANK_W) +: BSET_W];
            assign inv_page_set_c = inv_page_ppn_i[0 +: BSET_W];
        end else begin : g_bset_sub
            assign lk_set_c       = (page_mode_i && !lk_is_dtcm_c)
                                  ? {lk_pa_i[12 +: PPN_SET_W], lk_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : lk_pa_i[(6 + BANK_W) +: BSET_W];
            assign fill_set_c     = (page_mode_i && !fill_is_dtcm_c)
                                  ? {fill_pa_i[12 +: PPN_SET_W], fill_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : fill_pa_i[(6 + BANK_W) +: BSET_W];
            assign store_set_c    = (page_mode_i && !store_is_dtcm_c)
                                  ? {inv_store_pa_i[12 +: PPN_SET_W], inv_store_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : inv_store_pa_i[(6 + BANK_W) +: BSET_W];
            assign upd_set_c      = (page_mode_i && !upd_is_dtcm_c)
                                  ? {upd_store_pa_i[12 +: PPN_SET_W], upd_store_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : upd_store_pa_i[(6 + BANK_W) +: BSET_W];
            assign amo_set_c      = (page_mode_i && !amo_is_dtcm_c)
                                  ? {inv_amo_pa_i[12 +: PPN_SET_W], inv_amo_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : inv_amo_pa_i[(6 + BANK_W) +: BSET_W];
            assign snoop_set_c    = (page_mode_i && !snoop_is_dtcm_c)
                                  ? {inv_snoop_pa_i[12 +: PPN_SET_W], inv_snoop_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : inv_snoop_pa_i[(6 + BANK_W) +: BSET_W];
            assign cmo_set_c      = (page_mode_i && !cmo_is_dtcm_c)
                                  ? {inv_cmo_pa_i[12 +: PPN_SET_W], inv_cmo_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : inv_cmo_pa_i[(6 + BANK_W) +: BSET_W];
            assign l1_evict_set_c = (page_mode_i && !l1_evict_is_dtcm_c)
                                  ? {inv_l1_evict_pa_i[12 +: PPN_SET_W], inv_l1_evict_pa_i[(6 + BANK_W) +: BANK_SUB_W]}
                                  : inv_l1_evict_pa_i[(6 + BANK_W) +: BSET_W];
            assign inv_page_set_c = {inv_page_ppn_i[0 +: PPN_SET_W], {BANK_SUB_W{1'b0}}};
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

    // -------------------------------------------------------------------------
    // Set-Indexed Invalidation Probe Address (2:1 mux, RD=3 on way_tag_q)
    // Exact tag probe serves `eff_upd_store_c` (in-place byte update) and
    // `inv_page_i` (BANK_SUB_W==0); rare line invalidations flush their exact
    // 1 set via `valid_q` with zero tag reads and zero CAM explosion.
    // -------------------------------------------------------------------------
    logic [BSET_W-1:0] inv_probe_set_c;
    assign inv_probe_set_c = eff_upd_store_c ? upd_set_c : inv_page_set_c;

    // -------------------------------------------------------------------------
    // Way-Grouped 1D Unreset Compact Tag SRAM (`way_tag_q[BANK_SETS]`, 90b/way,
    // RD=3, WR=1; 16x360b = 5,760b per bank >= 2048b -> 1 clean SRAM macro/bank)
    // -------------------------------------------------------------------------
    logic [TAG_W-1:0] lk_way_tag_w   [0:WAYS-1];
    logic [TAG_W-1:0] fill_way_tag_w [0:WAYS-1];
    logic [TAG_W-1:0] inv_way_tag_w  [0:WAYS-1];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_W-1:0] dbg_way_tag_w  [0:WAYS-1];
    /* verilator lint_on UNUSEDSIGNAL */

    logic             tag_wr_en_c;
    logic [BSET_W-1:0] tag_wr_set_c;
    logic [WAY_W-1:0] tag_wr_way_c;
    logic [TAG_W-1:0] tag_wdata_c;
    logic [BSET_W-1:0] dbg_bset_idx_c;

    assign dbg_bset_idx_c = (BANK_SETS <= 1) ? {BSET_W{1'b0}} : dbg_set_i[BSET_W-1:0];

`ifdef FORMAL
    (* anyconst *) logic [BSET_W-1:0] f_sym_bset;
    (* anyconst *) logic [1:0]        f_sym_sec;
    (* anyconst *) logic [2:0]        f_sym_byte;
    logic [TAG_W-1:0] f_sym_way_tag_w [0:WAYS-1];
`endif

    logic [(WAYS*TAG_W)-1:0] lk_tag_row_w, fill_tag_row_w, inv_tag_row_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [(WAYS*TAG_W)-1:0] dbg_tag_row_w;
    /* verilator lint_on UNUSEDSIGNAL */
`ifdef FORMAL
    logic [(WAYS*TAG_W)-1:0] f_sym_tag_row_w;
`endif

    generate
        if (BANK_SETS <= 1) begin : g_tag_single
            logic [(WAYS*TAG_W)-1:0] way_tag_r;
            always_ff @(posedge clk_i) begin : way_tag_sram_ff
                if (tag_wr_en_c) begin
                    for (int unsigned w = 0; w < WAYS; w++) begin
                        if ((WAYS == 1) || (tag_wr_way_c == w[WAY_W-1:0])) begin
                            way_tag_r[w * TAG_W +: TAG_W] <= tag_wdata_c;
                        end
                    end
                end
            end
            assign lk_tag_row_w   = way_tag_r;
            assign fill_tag_row_w = way_tag_r;
            assign inv_tag_row_w  = way_tag_r;
`ifdef SYNTHESIS
            assign dbg_tag_row_w  = {(WAYS*TAG_W){1'b0}};
`else
            assign dbg_tag_row_w  = way_tag_r;
`endif
`ifdef FORMAL
            assign f_sym_tag_row_w = way_tag_r;
`endif
        end else begin : g_tag_arr
            (* ram_style = "block" *) logic [(WAYS*TAG_W)-1:0] way_tag_q [0:BANK_SETS-1];
            always_ff @(posedge clk_i) begin : way_tag_sram_ff
                if (tag_wr_en_c) begin
                    for (int unsigned w = 0; w < WAYS; w++) begin
                        if ((WAYS == 1) || (tag_wr_way_c == w[WAY_W-1:0])) begin
                            way_tag_q[tag_wr_set_c][w * TAG_W +: TAG_W] <= tag_wdata_c;
                        end
                    end
                end
            end
            assign lk_tag_row_w   = way_tag_q[lk_set_c];
            assign fill_tag_row_w = way_tag_q[fill_set_c];
            assign inv_tag_row_w  = way_tag_q[inv_probe_set_c];
`ifdef SYNTHESIS
            assign dbg_tag_row_w  = {(WAYS*TAG_W){1'b0}};
`else
            assign dbg_tag_row_w  = way_tag_q[dbg_bset_idx_c];
`endif
`ifdef FORMAL
            assign f_sym_tag_row_w = way_tag_q[f_sym_bset];
`endif
        end
        for (genvar gw = 0; gw < WAYS; gw = gw + 1) begin : g_way_tag_slice
            assign lk_way_tag_w[gw]   = lk_tag_row_w[gw * TAG_W +: TAG_W];
            assign fill_way_tag_w[gw] = fill_tag_row_w[gw * TAG_W +: TAG_W];
            assign inv_way_tag_w[gw]  = inv_tag_row_w[gw * TAG_W +: TAG_W];
            assign dbg_way_tag_w[gw]  = dbg_tag_row_w[gw * TAG_W +: TAG_W];
`ifdef FORMAL
            assign f_sym_way_tag_w[gw] = f_sym_tag_row_w[gw * TAG_W +: TAG_W];
`endif
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Set-Indexed Invalidation & Single-Port Store-Update Mask Generation
    // Only WAYS (2..4) 58-bit comparators total instead of BANK_LINES x 7 CAM!
    // -------------------------------------------------------------------------
    logic [BANK_LINES-1:0] inv_entry_mask_base_c;
    logic [BANK_LINES-1:0] inv_entry_mask_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [BANK_LINES-1:0] upd_entry_mask_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [BANK_SETS-1:0]  set_flush_c;
    logic [WAYS-1:0]       probe_inv_all_c;
    logic                  upd_fire_c;
    logic [IDX_W-1:0]      upd_target_idx_c;
    logic                  eff_inv_ctx_c;

    assign eff_inv_ctx_c = inv_context_i &&
                           (!inv_context_by_asid_i ||
                            (active_ctx_v_q && (active_ctx_q[CTX_ASID_LO +: 16] == inv_context_asid_i)));

    logic [BANK_SETS-1:0]  inv_page_set_flush_c;
    generate
        if (BANK_SETS <= 1) begin : g_invp_single
            assign inv_page_set_flush_c = inv_page_i ? 1'b1 : 1'b0;
        end else if (BANK_SUB_W == 0) begin : g_invp_strict
            always_comb begin : invp_strict_comb
                inv_page_set_flush_c = {BANK_SETS{1'b0}};
                for (int unsigned s = 0; s < BANK_SETS; s++) begin
                    if (inv_page_i) begin
                        if (!page_mode_i || ENABLE_DTCM_MODE) begin
                            inv_page_set_flush_c[s] = 1'b1;
                        end else if (eff_upd_store_c && (s[BSET_W-1:0] == inv_page_set_c)) begin
                            inv_page_set_flush_c[s] = 1'b1;
                        end
                    end
                end
            end
        end else begin : g_invp_sub
            always_comb begin : invp_sub_comb
                inv_page_set_flush_c = {BANK_SETS{1'b0}};
                for (int unsigned s = 0; s < BANK_SETS; s++) begin
                    if (inv_page_i) begin
                        if (!page_mode_i || ENABLE_DTCM_MODE) begin
                            inv_page_set_flush_c[s] = 1'b1;
                        end else if (s[BANK_SUB_W +: PPN_SET_W] == inv_page_ppn_i[0 +: PPN_SET_W]) begin
                            inv_page_set_flush_c[s] = 1'b1;
                        end
                    end
                end
            end
        end
    endgenerate

    always_comb begin : inv_upd_mask_comb
        logic [WAYS-1:0]      probe_inv_v;
        logic [WAYS-1:0]      probe_upd_v;
        logic                 upd_seen1_v, upd_multi_v;
        logic [IDX_W-1:0]     upd_idx_v;
        logic [BANK_SETS-1:0] set_flush_v;
        logic [57:0]          tag_pa_v;
        logic [IDX_W-1:0]     p_idx_v, idx_v;
        logic                 exact_inv_page_v;

        inv_entry_mask_base_c = {BANK_LINES{1'b0}};
        upd_entry_mask_c      = {BANK_LINES{1'b0}};
        probe_inv_v           = {WAYS{1'b0}};
        probe_upd_v           = {WAYS{1'b0}};
        upd_seen1_v           = 1'b0;
        upd_multi_v           = 1'b0;
        upd_idx_v             = {IDX_W{1'b0}};
        set_flush_v           = {BANK_SETS{1'b0}};
        tag_pa_v              = 58'd0;
        p_idx_v               = {IDX_W{1'b0}};
        idx_v                 = {IDX_W{1'b0}};

        exact_inv_page_v = inv_page_i && page_mode_i && (BANK_SUB_W == 0) &&
                           !ENABLE_DTCM_MODE && (BANK_SETS > 1) && !eff_upd_store_c;

        // 1. Set-level flush flags (ZERO tag array reads!)
        for (int unsigned s = 0; s < BANK_SETS; s++) begin
            set_flush_v[s] =
                inv_all_i ||
                eff_inv_ctx_c ||
                inv_page_set_flush_c[s] ||
                (eff_inv_store_c    && (s[BSET_W-1:0] == store_set_c)) ||
                (eff_upd_as_inv_c   && (s[BSET_W-1:0] == upd_set_c)) ||
                (eff_inv_amo_c      && (s[BSET_W-1:0] == amo_set_c)) ||
                (eff_inv_snoop_c    && (s[BSET_W-1:0] == snoop_set_c)) ||
                (eff_inv_cmo_c      && (s[BSET_W-1:0] == cmo_set_c)) ||
                (eff_inv_l1_evict_c && (s[BSET_W-1:0] == l1_evict_set_c));
        end
        set_flush_c = set_flush_v;

        // 2. Exact WAYS-wide probe on `inv_probe_set_c`
        for (int unsigned w = 0; w < WAYS; w++) begin
            p_idx_v  = (WAYS == 1) ? IDX_W'(inv_probe_set_c) : {inv_probe_set_c, w[WAY_W-1:0]};
            tag_pa_v = inv_way_tag_w[w][TAG_PA_LO +: 58];
            if (valid_q[p_idx_v]) begin
                if (set_flush_v[inv_probe_set_c] ||
                    (spec_squash_i && spec_q[p_idx_v]) ||
                    (exact_inv_page_v && (tag_pa_v[57:6] == inv_page_ppn_i)) ||
                    (eff_upd_store_c  && (tag_pa_v == upd_line_c) &&
                                         !sector_valid_q[p_idx_v][upd_sec_c])) begin
                    probe_inv_v[w] = 1'b1;
                end else if (eff_upd_store_c && (tag_pa_v == upd_line_c)) begin
                    probe_upd_v[w] = 1'b1;
                    if (!upd_seen1_v) begin
                        upd_seen1_v = 1'b1;
                        upd_idx_v   = p_idx_v;
                    end else begin
                        upd_multi_v = 1'b1;
                    end
                end
            end
        end

        probe_inv_all_c = upd_multi_v ? (probe_inv_v | probe_upd_v) : probe_inv_v;

        // 3. Combine per-set flush, speculative squash, and probed-set matches
        for (int unsigned s = 0; s < BANK_SETS; s++) begin
            for (int unsigned w = 0; w < WAYS; w++) begin
                idx_v = (WAYS == 1) ? IDX_W'(s[BSET_W-1:0]) : {s[BSET_W-1:0], w[WAY_W-1:0]};
                if (valid_q[idx_v]) begin
                    if (set_flush_v[s] || (spec_squash_i && spec_q[idx_v])) begin
                        inv_entry_mask_base_c[idx_v] = 1'b1;
                    end else if (s[BSET_W-1:0] == inv_probe_set_c) begin
                        if (probe_inv_all_c[w]) begin
                            inv_entry_mask_base_c[idx_v] = 1'b1;
                        end else if (probe_upd_v[w]) begin
                            upd_entry_mask_c[idx_v] = 1'b1;
                        end
                    end
                end
            end
        end

        if (upd_multi_v) begin
            upd_fire_c       = 1'b0;
            upd_target_idx_c = {IDX_W{1'b0}};
        end else begin
            upd_fire_c       = upd_seen1_v;
            upd_target_idx_c = upd_idx_v;
        end
    end

    // Lookup hit & combinational compact tag match (0 wait cycles, 90b/way + 1x 67b ctx!)
    logic [WAYS-1:0]  way_match_c;
    logic [WAYS-1:0]  lk_way_inv_base_c;
    logic             raw_hit_c;
    logic [WAY_W-1:0] hit_way_c;
    logic [IDX_W-1:0] hit_idx_c;
    logic [63:0]      hit_data_c;

    always_comb begin : lookup_comb
        logic             ver_ok_v, tag_ok_v, way_en_v;
        logic [IDX_W-1:0] r_idx_v;
        logic [WAY_W-1:0] hw_v;
        logic             found_v;
        logic [TAG_W-1:0] t_v;
        logic             lk_set_fl_v, lk_is_probe_v;

        ver_ok_v          = 1'b0;
        tag_ok_v          = 1'b0;
        way_en_v          = 1'b0;
        r_idx_v           = {IDX_W{1'b0}};
        hw_v              = {WAY_W{1'b0}};
        found_v           = 1'b0;
        way_match_c       = {WAYS{1'b0}};
        lk_way_inv_base_c = {WAYS{1'b0}};
        t_v               = {TAG_W{1'b0}};
        lk_set_fl_v       = set_flush_c[lk_set_c];
        lk_is_probe_v     = (lk_set_c == inv_probe_set_c);

        for (int unsigned w = 0; w < WAYS; w++) begin
            r_idx_v = (WAYS == 1) ? IDX_W'(lk_set_c) : {lk_set_c, w[WAY_W-1:0]};
            t_v     = lk_way_tag_w[w];
            if (ENABLE_DTCM_MODE) begin
                way_en_v = lk_is_dtcm_c ? (w[WAY_W-1:0] == lk_dtcm_way_c) : (w < CACHE_WAYS);
            end else begin
                way_en_v = 1'b1;
            end
            if (MUT_STALE_VER) begin
                ver_ok_v = 1'b1;
            end else begin
                ver_ok_v = (t_v[TAG_IGEN_LO +: 16] == lk_line_inst_gen_i) &&
                           (t_v[TAG_VER_LO  +: 16] == lk_line_ver_i);
            end
            tag_ok_v = way_en_v &&
                       valid_q[r_idx_v] &&
                       lk_ctx_match_c &&
                       (lk_bank_c == BANK_ID_VEC) &&
                       (t_v[TAG_PA_LO +: 58] == lk_pa_line_c) &&
                       ((sector_valid_q[r_idx_v] & lk_sec_mask_c) == lk_sec_mask_c) &&
                       ver_ok_v;
            way_match_c[w]       = tag_ok_v && !lk_cross_64b_c;
            lk_way_inv_base_c[w] = valid_q[r_idx_v] &&
                                   (lk_set_fl_v ||
                                    (spec_squash_i && spec_q[r_idx_v]) ||
                                    (lk_is_probe_v && probe_inv_all_c[w]));
            if (!found_v && way_match_c[w]) begin
                found_v = 1'b1;
                hw_v    = w[WAY_W-1:0];
            end
        end

        raw_hit_c = found_v;
        hit_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
        hit_idx_c = (WAYS == 1) ? IDX_W'(lk_set_c) : {lk_set_c, hit_way_c};
    end

    // Wave 15A-3: 1-Cycle Context Flash-Invalidate decision (DAG, zero loop!)
    logic fill_base_ok_c;
    logic fill_ctx_spec_blk_c, fill_ctx_pin_blk_c, ctx_flash_inv_c;
    assign fill_base_ok_c = fill_valid_i && (fill_bank_c == BANK_ID_VEC) &&
                            fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
                            (fill_sector_mask_i != 4'b0000) &&
                            !inv_any_fill_c && !upd_fire_c &&
                            (!ENABLE_DTCM_MODE || fill_is_dtcm_c || (CACHE_WAYS > 0));
    assign fill_ctx_spec_blk_c = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i && (|(valid_q & ~spec_q));
    assign fill_ctx_pin_blk_c  = !MUT_IGNORE_PIN && lk_valid_i && lk_pin_i && !inv_any_lk_c &&
                                 raw_hit_c && !lk_way_inv_base_c[hit_way_c];
    assign ctx_flash_inv_c     = fill_base_ok_c && fill_ctx_diff_c &&
                                 !fill_ctx_spec_blk_c && !fill_ctx_pin_blk_c;
    assign inv_entry_mask_c    = ctx_flash_inv_c ? valid_q : inv_entry_mask_base_c;

    // -------------------------------------------------------------------------
    // O(1) Decoupled Zero-Scrub Selector & True-1RW Arbitration Priority:
    //   * Legacy 1R1W (`USE_ICS55_HARD_SRAM=0`): `upd_fire_c > fill_ok_c > scrub_fire_c`
    //     (bit-exact original behavior).
    //   * Hard-SRAM 1RW (`USE_ICS55_HARD_SRAM=1`): `upd_fire_c > scrub_fire_c > lk_hit_o > fill_ok_c`
    //     so committed-store updates and security zero-scrub NEVER drop or starve,
    //     while contended lookups cleanly assert `lk_fallback_o` to L1D and clean
    //     advisory fills yield to active lookup hits (zero corrupted reads, zero
    //     lost updates, zero simultaneous read+write on any 1RW macro).
    // -------------------------------------------------------------------------
    logic                  scrub_any_c, scrub_fire_c;
    logic [IDX_W-1:0]      scrub_idx_c;
    logic [BSET_W-1:0]     scrub_set_c;
    logic [WAY_W-1:0]      scrub_way_c;

    always_comb begin : scrub_pick_comb
        logic             p_found_v, sp_found_v, ev_found_v;
        logic [WAY_W-1:0] p_way_v, sp_way_v, ev_way_v;
        logic [IDX_W-1:0] sp_idx_v, ev_idx_v;

        p_found_v  = 1'b0;
        p_way_v    = {WAY_W{1'b0}};
        sp_found_v = 1'b0;
        sp_way_v   = {WAY_W{1'b0}};
        sp_idx_v   = {IDX_W{1'b0}};
        ev_found_v = 1'b0;
        ev_way_v   = {WAY_W{1'b0}};
        ev_idx_v   = {IDX_W{1'b0}};

        for (int unsigned w = 0; w < WAYS; w++) begin
            if (!p_found_v && probe_inv_all_c[w]) begin
                p_found_v = 1'b1;
                p_way_v   = w[WAY_W-1:0];
            end
            sp_idx_v = (WAYS == 1) ? IDX_W'(last_spec_set_q) : {last_spec_set_q, w[WAY_W-1:0]};
            if (!sp_found_v && spec_squash_i && valid_q[sp_idx_v] && spec_q[sp_idx_v]) begin
                sp_found_v = 1'b1;
                sp_way_v   = w[WAY_W-1:0];
            end
            ev_idx_v = (WAYS == 1) ? IDX_W'(l1_evict_set_c) : {l1_evict_set_c, w[WAY_W-1:0]};
            if (!ev_found_v && eff_inv_l1_evict_c && valid_q[ev_idx_v]) begin
                ev_found_v = 1'b1;
                ev_way_v   = w[WAY_W-1:0];
            end
        end

        scrub_any_c = 1'b0;
        scrub_idx_c = {IDX_W{1'b0}};
        if (ev_found_v) begin
            scrub_any_c = 1'b1;
            scrub_idx_c = (WAYS == 1) ? IDX_W'(l1_evict_set_c) : {l1_evict_set_c, ev_way_v};
        end else if (sp_found_v) begin
            scrub_any_c = 1'b1;
            scrub_idx_c = (WAYS == 1) ? IDX_W'(last_spec_set_q) : {last_spec_set_q, sp_way_v};
        end else if (p_found_v) begin
            scrub_any_c = 1'b1;
            scrub_idx_c = (WAYS == 1) ? IDX_W'(inv_probe_set_c) : {inv_probe_set_c, p_way_v};
        end else if (scrub_pend_q[scrub_ptr_q] && !valid_q[scrub_ptr_q]) begin
            scrub_any_c = 1'b1;
            scrub_idx_c = scrub_ptr_q;
        end
        if (USE_ICS55_HARD_SRAM) begin
            scrub_fire_c = !MUT_NO_SCRUB && scrub_any_c && !upd_fire_c;
        end else begin
            scrub_fire_c = !MUT_NO_SCRUB && scrub_any_c && !upd_fire_c && !fill_valid_i;
        end
    end

    generate
        if (BANK_SETS <= 1) begin : g_sc_set1
            assign scrub_set_c = {BSET_W{1'b0}};
        end else if (WAYS == 1) begin : g_sc_w1
            assign scrub_set_c = scrub_idx_c[BSET_W-1:0];
        end else begin : g_sc_wn
            assign scrub_set_c = scrub_idx_c[WAY_W +: BSET_W];
        end
        if (WAYS == 1) begin : g_sc_way1
            assign scrub_way_c = {WAY_W{1'b0}};
        end else begin : g_sc_wayn
            assign scrub_way_c = scrub_idx_c[WAY_W-1:0];
        end
    endgenerate

    logic lk_inv_blocked_c;
    logic lk_1rw_blocked_c;
    assign lk_inv_blocked_c      = inv_any_lk_c || lk_way_inv_base_c[hit_way_c];
    assign lk_1rw_blocked_c      = USE_ICS55_HARD_SRAM && (upd_fire_c || scrub_fire_c);
    assign lk_hit_o              = lk_valid_i && raw_hit_c && !lk_inv_blocked_c && !lk_1rw_blocked_c;
    assign lk_fallback_o         = lk_valid_i && !lk_hit_o;
    assign lk_raw_hit_o          = raw_hit_c;
    assign lk_inv_blocked_o      = lk_inv_blocked_c;
    assign lk_hit_way_o          = hit_way_c[0];
    assign lk_hit_sec_valid_o    = lk_hit_o ? sector_valid_q[hit_idx_c] : 4'b0000;
    assign lk_data_o             = (!SYNC_DATA_RD && !USE_ICS55_HARD_SRAM && lk_hit_o) ? hit_data_c : 64'd0;
    assign lk_rline_q_o          = sram_rline_w;
    assign sram_active_slices_o  = sram_active_slices_w;
    assign l0_hit_suppress_l1d_o = lk_hit_o;
    assign lk_1rw_conflict_o     = USE_ICS55_HARD_SRAM && lk_valid_i && raw_hit_c && !lk_inv_blocked_c && lk_1rw_blocked_c;

    // Fill victim selection & security gating.
    // Strict single write port: mandatory `upd_fire_c` takes priority over advisory fill;
    // in 1RW hard-SRAM mode, advisory fills also yield to active `scrub_fire_c` / `lk_hit_o`.
    logic             fill_1rw_blocked_c;
    assign fill_1rw_blocked_c = USE_ICS55_HARD_SRAM && (scrub_fire_c || lk_hit_o);

    logic [WAYS-1:0]  fill_merge_c;
    logic [WAY_W-1:0] fill_way_c;
    logic [IDX_W-1:0] fill_target_idx_c;
    logic             fill_refuse_evict_c;
    logic             fill_ok_c;
    logic             fill_evicts_c;

    always_comb begin : fill_decide_comb
        logic [WAYS-1:0]      merge_raw_v, same_page_v, f_way_inv_v;
        logic [WAYS-1:0]      way_free_v, way_pin_v, way_spblk_v, way_evict_v, way_elig_v;
        logic                 spec_conflict_v, merge_found_v, free_found_v;
        logic                 sp_found_v, ev_found_v, sp_spec_found_v;
        logic [WAY_W-1:0]     merge_w_v, free_w_v, sp_w_v, ev_w_v, sp_spec_w_v, vict_w_v, alt2_v;
        logic [LPP_CNT_W-1:0] sp_cnt_v;
        logic [IDX_W-1:0]     f_idx_v;
        logic [TAG_W-1:0]     ft_v;
        logic                 f_set_fl_v, f_is_probe_v;

        merge_raw_v     = {WAYS{1'b0}};
        fill_merge_c    = {WAYS{1'b0}};
        same_page_v     = {WAYS{1'b0}};
        f_way_inv_v     = {WAYS{1'b0}};
        way_free_v      = {WAYS{1'b0}};
        way_pin_v       = {WAYS{1'b0}};
        way_spblk_v     = {WAYS{1'b0}};
        way_evict_v     = {WAYS{1'b0}};
        way_elig_v      = {WAYS{1'b0}};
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
        ft_v            = {TAG_W{1'b0}};
        f_set_fl_v      = set_flush_c[fill_set_c];
        f_is_probe_v    = (fill_set_c == inv_probe_set_c);

        for (int unsigned w = 0; w < WAYS; w++) begin
            f_idx_v = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, w[WAY_W-1:0]};
            ft_v    = fill_way_tag_w[w];

            if (ENABLE_DTCM_MODE) begin
                way_elig_v[w] = fill_is_dtcm_c ? (w[WAY_W-1:0] == fill_dtcm_way_c) : (w < CACHE_WAYS);
            end else begin
                way_elig_v[w] = 1'b1;
            end

            f_way_inv_v[w] = valid_q[f_idx_v] &&
                             (f_set_fl_v ||
                              (spec_squash_i && spec_q[f_idx_v]) ||
                              (f_is_probe_v && probe_inv_all_c[w]));

            merge_raw_v[w] = way_elig_v[w] && valid_q[f_idx_v] && !f_way_inv_v[w] &&
                             fill_ctx_match_c &&
                             (ft_v[TAG_PA_LO   +: 58] == fill_pa_line_c) &&
                             (ft_v[TAG_IGEN_LO +: 16] == fill_line_inst_gen_i) &&
                             (ft_v[TAG_VER_LO  +: 16] == fill_line_ver_i);

            if (!MUT_SPEC_EVICT_COMMITTED && fill_spec_i && merge_raw_v[w] && !spec_q[f_idx_v]) begin
                spec_conflict_v = 1'b1;
            end
            fill_merge_c[w] = merge_raw_v[w] &&
                              (!fill_spec_i || spec_q[f_idx_v] || MUT_SPEC_EVICT_COMMITTED);

            same_page_v[w] = way_elig_v[w] && page_mode_i && !fill_is_dtcm_c &&
                             valid_q[f_idx_v] && !f_way_inv_v[w] &&
                             fill_ctx_match_c &&
                             (ft_v[TAG_PA_LO + 6 +: 52] == fill_ppn_c);
            if (same_page_v[w]) sp_cnt_v = sp_cnt_v + LPP_CNT_W'(1);

            way_free_v[w]  = way_elig_v[w] && (!valid_q[f_idx_v] || f_way_inv_v[w]);
            way_pin_v[w]   = (!MUT_IGNORE_PIN && lk_valid_i && lk_pin_i && !inv_any_lk_c &&
                              !lk_way_inv_base_c[w] && way_match_c[w] && (lk_set_c == fill_set_c));
            way_spblk_v[w] = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i &&
                             valid_q[f_idx_v] && !f_way_inv_v[w] && !spec_q[f_idx_v];
            way_evict_v[w] = way_elig_v[w] && (way_free_v[w] || (!way_pin_v[w] && !way_spblk_v[w]));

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

        if (fill_ctx_diff_c) begin
            // Context change while bank holds valid lines: either perform 1-cycle
            // Flash-Invalidate (fill_ok_c=0, next cycle empty bank installs) OR
            // refuse if blocked by speculative/pinned protection.
            fill_way_c          = {WAY_W{1'b0}};
            fill_refuse_evict_c = fill_ctx_spec_blk_c || fill_ctx_pin_blk_c;
        end else if (ENABLE_DTCM_MODE && fill_is_dtcm_c) begin
            fill_way_c = fill_dtcm_way_c;
            if (spec_conflict_v || (!merge_found_v && !way_evict_v[fill_dtcm_way_c])) begin
                fill_refuse_evict_c = 1'b1;
            end
        end else if (spec_conflict_v) begin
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

        fill_ok_c         = fill_base_ok_c && !fill_ctx_diff_c && !fill_refuse_evict_c && !fill_1rw_blocked_c;
        fill_target_idx_c = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, fill_way_c};
        fill_evicts_c     = fill_ok_c && !merge_found_v &&
                            valid_q[fill_target_idx_c] && !f_way_inv_v[fill_way_c];
    end

    // Eviction tag readout reuses fill_way_tag_w[fill_way_c] (0 extra SRAM read ports!)
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_W-1:0] evict_tag_c;
    /* verilator lint_on UNUSEDSIGNAL */
    assign evict_tag_c       = fill_way_tag_w[fill_way_c];
    assign fill_installed_o  = fill_ok_c;
    assign fill_rejected_o   = fill_valid_i && (fill_bank_c == BANK_ID_VEC) && !fill_ok_c;
    assign evict_valid_o     = fill_evicts_c;
    assign evict_pa_line_o   = fill_evicts_c ? evict_tag_c[TAG_PA_LO +: 58]      : 58'd0;
    assign evict_inst_gen_o  = fill_evicts_c ? evict_tag_c[TAG_IGEN_LO +: 16]    : 16'd0;
    assign evict_ppn_o       = fill_evicts_c ? evict_tag_c[TAG_PA_LO + 6 +: 52]  : 52'd0;
    assign evict_refused_o   = fill_base_ok_c && fill_refuse_evict_c;

    // Tag SRAM 1W control (fill > scrub; compact 90b word)
    always_comb begin : tag_wr_mux_comb
        if (fill_ok_c) begin
            tag_wr_en_c  = 1'b1;
            tag_wr_set_c = fill_set_c;
            tag_wr_way_c = fill_way_c;
            tag_wdata_c  = {fill_pa_line_c,
                            fill_line_inst_gen_i,
                            fill_line_ver_i};
        end else if (scrub_fire_c) begin
            tag_wr_en_c  = 1'b1;
            tag_wr_set_c = scrub_set_c;
            tag_wr_way_c = scrub_way_c;
            tag_wdata_c  = {TAG_W{1'b0}};
        end else begin
            tag_wr_en_c  = 1'b0;
            tag_wr_set_c = {BSET_W{1'b0}};
            tag_wr_way_c = {WAY_W{1'b0}};
            tag_wdata_c  = {TAG_W{1'b0}};
        end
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

    // Debug index (computed before data SRAM generate so g_behav_sram can serve dbg_data_w0_w)
    logic [IDX_W-1:0] dbg_idx_c;
    logic [WAY_W-1:0] dbg_way_sel_c;
    assign dbg_way_sel_c = (WAYS == 1) ? {WAY_W{1'b0}} : dbg_way_i[WAY_W-1:0];
    assign dbg_idx_c     = (WAYS == 1) ? IDX_W'(dbg_bset_idx_c)
                                       : {dbg_bset_idx_c, dbg_way_sel_c};

    // -------------------------------------------------------------------------
    // Data SRAM Array: Parameter-Selectable 55nm Hard-SRAM (`4x 64x128 1RW`)
    // vs Legacy Unreset Bulk Behavioral 1R1W `$mem_v2` (NO if (rst_i)!)
    // -------------------------------------------------------------------------
    logic [3:0] sram_rd_slice_mask_c;
    assign sram_rd_slice_mask_c = lk_sec_mask_c | (lk_extra_sec_mask_i & sector_valid_q[hit_idx_c]);

    generate
        if (USE_ICS55_HARD_SRAM) begin : g_ics55_hard_sram
            logic [IDX_W-1:0] sram_1rw_addr_c;
            assign sram_1rw_addr_c = sram_wr_en_c ? sram_wr_addr_c : hit_idx_c;

            w4_tile_l0_data_ics55 #(
                .DEPTH (BANK_LINES)
            ) u_ics55_data (
                .clk_i           (clk_i),
                .rd_en_i         (lk_hit_o),
                .rd_slice_mask_i (sram_rd_slice_mask_c),
                .wr_en_i         (sram_wr_en_c),
                .addr_i          (sram_1rw_addr_c),
                .wdata_i         (sram_wdata_c),
                .wbe_i           (sram_wbe_c),
                .rdata_o         (sram_rline_w),
                .active_slices_o (sram_active_slices_w),
                .rst_i           (rst_i),
                .mbist_en_i      (mbist_en_i),
                .mbist_we_i      (mbist_we_i),
                .mbist_addr_i    (mbist_addr_i),
                .mbist_din_i     (mbist_din_i),
                .mbist_dout_o    (mbist_dout_o)
`ifdef FORMAL
                , .f_mem_flat_o  (f_mem_flat_w)
`endif
            );

            assign hit_data_c    = 64'd0;
            assign dbg_data_w0_w = 64'd0;
        end else begin : g_behav_sram
            /* verilator lint_off UNUSEDSIGNAL */
            wire unused_mbist_beh_w = &{1'b0, mbist_en_i, mbist_we_i, mbist_addr_i, mbist_din_i};
            /* verilator lint_on UNUSEDSIGNAL */
            assign mbist_dout_o = 128'd0;
            (* ram_style = "block" *) logic [511:0] data_mem_q [0:BANK_LINES-1];
            logic [511:0] sram_rline_q;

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
            end

            assign sram_rline_w = sram_rline_q;

            always_comb begin : behav_slice_act_comb
                logic [3:0] rd_m_v, wr_m_v;
                rd_m_v = lk_hit_o ? sram_rd_slice_mask_c : 4'b0000;
                for (int unsigned s = 0; s < 4; s++) begin
                    wr_m_v[s] = sram_wr_en_c && (|sram_wbe_c[s * 16 +: 16]);
                end
                sram_active_slices_w = rd_m_v | wr_m_v;
            end

            if (SYNC_DATA_RD) begin : g_sync_data_out
                assign hit_data_c = 64'd0;
            end else begin : g_comb_data_out
                always_comb begin : comb_data_extract
                    logic [511:0] hit_line_v;
                    logic [2:0]   w0, w1;
                    logic [127:0] two_words;
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [127:0] shifted_words;
                    /* verilator lint_on UNUSEDSIGNAL */
                    hit_line_v    = data_mem_q[hit_idx_c];
                    w0            = lk_pa_i[5:3];
                    w1            = (w0 == 3'd7) ? 3'd7 : (w0 + 3'd1);
                    two_words     = {hit_line_v[w1 * 64 +: 64],
                                     hit_line_v[w0 * 64 +: 64]};
                    shifted_words = two_words >> {lk_pa_i[2:0], 3'b000};
                    case (lk_size_i)
                        2'd0:    hit_data_c = {56'd0, shifted_words[7:0]};
                        2'd1:    hit_data_c = {48'd0, shifted_words[15:0]};
                        2'd2:    hit_data_c = {32'd0, shifted_words[31:0]};
                        default: hit_data_c = shifted_words[63:0];
                    endcase
                end
            end

`ifdef SYNTHESIS
            assign dbg_data_w0_w = 64'd0;
`else
            assign dbg_data_w0_w = data_mem_q[dbg_idx_c][63:0];
`endif

`ifdef FORMAL
            for (genvar gfd = 0; gfd < BANK_LINES; gfd = gfd + 1) begin : g_f_behav_flat
                assign f_mem_flat_w[gfd * 512 +: 512] = data_mem_q[gfd];
            end
`endif
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Compact Resettable Control State
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ctrl_reset_ff
        if (rst_i) begin
            valid_q         <= {BANK_LINES{1'b0}};
            spec_q          <= {BANK_LINES{1'b0}};
            scrub_pend_q    <= {BANK_LINES{1'b0}};
            sram_clean_q    <= {BANK_LINES{1'b0}};
            plru_q          <= {BANK_SETS{1'b0}};
            active_ctx_q    <= {CTX_W{1'b0}};
            active_ctx_v_q  <= 1'b0;
            scrub_ptr_q     <= {IDX_W{1'b0}};
            last_spec_set_q <= {BSET_W{1'b0}};
            for (int unsigned s = 0; s < BANK_SETS; s++) begin
                rr_q[s] <= {WAY_W{1'b0}};
            end
            for (int unsigned idx = 0; idx < BANK_LINES; idx++) begin
                sector_valid_q[idx] <= 4'b0000;
            end
        end else begin
            // Invalidation (including 1-cycle Context Flash-Invalidate) clears
            // validity immediately and schedules zero-scrub.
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

            scrub_ptr_q <= scrub_ptr_q + IDX_W'(1);
            if (fill_valid_i && (fill_bank_c == BANK_ID_VEC) && fill_spec_i) begin
                last_spec_set_q <= fill_set_c;
            end

            // Active context update on 1-cycle Flash-Invalidate or empty-bank fill
            if (ctx_flash_inv_c || fill_ok_c) begin
                active_ctx_q   <= fill_ctx_c;
                active_ctx_v_q <= 1'b1;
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

    // Debug & event pulses (debug data/tag SRAM readback gated off under SYNTHESIS
    // so data_mem_q closes strictly as 1R1W SRAM and way_tag_q as 3R1W SRAM)
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_W-1:0] dbg_tag_sel_c;
    /* verilator lint_on UNUSEDSIGNAL */
    assign dbg_tag_sel_c       = dbg_way_tag_w[dbg_way_sel_c];
    assign dbg_valid_o         = valid_q[dbg_idx_c];
    assign dbg_pa_line_o       = dbg_tag_sel_c[TAG_PA_LO +: 58];
    assign dbg_sector_valid_o  = sector_valid_q[dbg_idx_c];
    assign dbg_line_inst_gen_o = dbg_tag_sel_c[TAG_IGEN_LO +: 16];
    assign dbg_line_ver_o      = dbg_tag_sel_c[TAG_VER_LO +: 16];
    assign dbg_data_w0_o       = dbg_data_w0_w;
    assign dbg_spec_o          = spec_q[dbg_idx_c];
    assign dbg_scrub_pend_o    = scrub_pend_q[dbg_idx_c];

    assign ev_fill_o           = fill_ok_c;
    assign ev_fill_refused_o   = fill_rejected_o;
    assign ev_inv_o            = |inv_entry_mask_c;
    assign ev_scrub_o          = scrub_fire_c ||
                                 (!MUT_NO_SCRUB && fill_ok_c && !(|fill_merge_c) && (fill_sector_mask_i != 4'b1111));
    assign ev_evict_refused_o  = evict_refused_o;

`ifdef FORMAL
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
            // L0-hit L1D-suppress telemetry matches exact clean hit
            assert(l0_hit_suppress_l1d_o == lk_hit_o);
            // Idle bank puts all 4 data SRAM slices to sleep
            if (!lk_hit_o && !sram_wr_en_c) begin
                assert(sram_active_slices_o == 4'b0000);
            end
            // True single-port 1RW hard-SRAM arbitration safety invariants
            if (USE_ICS55_HARD_SRAM) begin
                // Never simultaneously read and write any 1RW SRAM macro
                assert(!(lk_hit_o && sram_wr_en_c));
                // Strict priority order: upd_fire_c > scrub_fire_c > lk_hit_o > fill_ok_c
                if (upd_fire_c) begin
                    assert(!scrub_fire_c && !lk_hit_o && !fill_ok_c);
                end
                if (scrub_fire_c) begin
                    assert(!lk_hit_o && !fill_ok_c);
                end
                if (lk_hit_o) begin
                    assert(!fill_ok_c);
                end
                // Contended lookup cleanly falls back to L1D (zero corrupted read)
                if (lk_valid_i && (upd_fire_c || scrub_fire_c)) begin
                    assert(!lk_hit_o && lk_fallback_o);
                end
                // Slice CEB gating on single-port lookup hit
                if (lk_hit_o && (lk_extra_sec_mask_i == 4'b0000)) begin
                    assert(sram_active_slices_o == lk_sec_mask_c);
                end
            end
        end
    end

    genvar f_w;
    generate
        for (f_w = 0; f_w < WAYS; f_w = f_w + 1) begin : g_formal_bank_way
            wire [IDX_W-1:0] f_idx_w  = (WAYS == 1) ? IDX_W'(f_sym_bset) : {f_sym_bset, f_w[WAY_W-1:0]};
            wire [511:0]     f_line_w = f_mem_flat_w[f_idx_w * 512 +: 512];
            wire [TAG_W-1:0] f_tag_w  = f_sym_way_tag_w[f_w];
            wire [57:0]      f_pa_w  = f_tag_w[TAG_PA_LO   +: 58];
            wire [15:0]      f_ig_w  = f_tag_w[TAG_IGEN_LO +: 16];
            wire [15:0]      f_vr_w  = f_tag_w[TAG_VER_LO  +: 16];
            wire [15:0]      f_pm_w  = active_ctx_q[CTX_PERM_LO +: 16];
            wire [15:0]      f_as_w  = active_ctx_q[CTX_ASID_LO +: 16];
            wire [15:0]      f_ow_w  = active_ctx_q[CTX_OWN_LO  +: 16];
            wire [1:0]       f_ht_w  = active_ctx_q[CTX_HART_LO +: 2];
            wire [1:0]       f_pr_w  = active_ctx_q[CTX_PRIV_LO +: 2];
            wire             f_vi_w  = active_ctx_q[CTX_VIRT_BIT];
            wire [13:0]      f_vm_w  = active_ctx_q[CTX_VMID_LO +: 14];

            wire [BSET_W-1:0] f_pa_bset_w;
            if (BANK_SETS <= 1) begin : g_f_bset1
                assign f_pa_bset_w = {BSET_W{1'b0}};
            end else if (BANK_SUB_W == 0) begin : g_f_bset_strict
                assign f_pa_bset_w = f_pa_w[6 +: BSET_W];
            end else begin : g_f_bset_sub
                assign f_pa_bset_w = {f_pa_w[6 +: PPN_SET_W], f_pa_w[BANK_W +: BANK_SUB_W]};
            end

            always @(posedge clk_i) begin : formal_bank_way_props
                if (f_past_valid_q && !rst_i && page_mode_i) begin
                    // 1. Clean-scrubbed SRAM entries hold strictly zero data & metadata
                    if (sram_clean_q[f_idx_w]) begin
                        assert(!valid_q[f_idx_w]);
                        assert(!scrub_pend_q[f_idx_w]);
                        assert(sector_valid_q[f_idx_w] == 4'd0);
                        assert(f_pa_w                  == 58'd0);
                        assert(f_ig_w                  == 16'd0);
                        assert(f_vr_w                  == 16'd0);
                        assert(f_line_w[f_sym_sec * 128 +: 128] == 128'd0);
                    end
                    if (!valid_q[f_idx_w]) begin
                        assert(sector_valid_q[f_idx_w] == 4'd0);
                        assert(!spec_q[f_idx_w]);
                    end else begin
                        assert(active_ctx_v_q);
                        assert(!scrub_pend_q[f_idx_w]);
                        assert(!sram_clean_q[f_idx_w]);
                    end

                    // 2. Unpopulated sectors on valid entries are physically zeroed
                    if (valid_q[f_idx_w] && !sector_valid_q[f_idx_w][f_sym_sec]) begin
                        assert(f_line_w[f_sym_sec * 128 +: 128] == 128'd0);
                    end

                    // 3. Bank & set placement invariants: XOR bank hash == BANK_ID & set == f_sym_bset
                    if (valid_q[f_idx_w]) begin
                        if (BANK_W == 2) begin
                            assert((f_pa_w[1:0] ^ f_pa_w[3:2] ^ f_pa_w[5:4] ^ f_pa_w[7:6]) == BANK_ID_VEC);
                        end else begin
                            assert((f_pa_w[0] ^ f_pa_w[6]) == BANK_ID_VEC);
                        end
                        if (BANK_SETS > 1) begin
                            assert(f_pa_bset_w == f_sym_bset);
                        end
                    end

                    // 4. No cross-domain or stale-version lookup hit (Context Flash-Invalidate!)
                    if (lk_hit_o && (hit_idx_c == f_idx_w)) begin
                        assert(valid_q[f_idx_w]);
                        assert(active_ctx_v_q);
                        assert(f_pa_w == lk_pa_line_c);
                        assert(f_ht_w == lk_hart_id_i);
                        assert(f_pr_w == lk_priv_i);
                        assert(f_vi_w == lk_virt_i);
                        assert(f_vm_w == lk_vmid_i);
                        assert(f_as_w == lk_asid_i);
                        assert(f_pm_w == lk_perm_gen_i);
                        assert(f_ow_w == lk_owner_gen_i);
                        assert(f_ig_w == lk_line_inst_gen_i);
                        assert(f_vr_w == lk_line_ver_i);
                    end

                    // 5. Speculative fills never evict or mutate committed entries
                    if (fill_spec_i && evict_valid_o && (fill_target_idx_c == f_idx_w)) begin
                        assert(spec_q[f_idx_w]);
                    end
                    if (!$past(rst_i) &&
                        $past(fill_spec_i) &&
                        $past(valid_q[f_idx_w]) &&
                        !$past(spec_q[f_idx_w]) &&
                        !$past(inv_entry_mask_base_c[f_idx_w]) &&
                        !$past(upd_entry_mask_c[f_idx_w])) begin
                        assert(valid_q[f_idx_w]);
                        assert(!spec_q[f_idx_w]);
                        assert(active_ctx_q            == $past(active_ctx_q));
                        assert(f_pa_w                  == $past(f_pa_w));
                        assert(sector_valid_q[f_idx_w] == $past(sector_valid_q[f_idx_w]));
                        assert(f_line_w[f_sym_sec * 128 +: 128] ==
                               $past(f_line_w[f_sym_sec * 128 +: 128]));
                    end

                    // 6. Pinned lookup hit survives next clock intact
                    if (!$past(rst_i) &&
                        $past(lk_valid_i && lk_pin_i && lk_hit_o) &&
                        ($past(hit_idx_c) == f_idx_w)) begin
                        assert(valid_q[f_idx_w]);
                        assert(f_pa_w == $past(f_pa_w));
                        assert(f_as_w == $past(f_as_w));
                        assert(f_pr_w == $past(f_pr_w));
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
                        ($past(f_pa_w) == $past(snoop_line_c)) &&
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
                            assert(f_line_w[($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                   $past(upd_store_wdata_i[f_sym_byte * 8 +: 8]));
                        end else begin
                            assert(f_line_w[($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                   $past(f_line_w[(upd_word_c * 64) + (f_sym_byte * 8) +: 8]));
                        end
                    end

                    // 10. 1RW synchronous 1-cycle read integrity (zero stale read from gated slices!)
                    if (USE_ICS55_HARD_SRAM && !$past(rst_i) &&
                        $past(lk_hit_o) && ($past(hit_idx_c) == f_idx_w) &&
                        $past(sram_rd_slice_mask_c[f_sym_sec])) begin
                        assert(lk_rline_q_o[f_sym_sec * 128 +: 128] ==
                               $past(f_line_w[f_sym_sec * 128 +: 128]));
                    end

                    // 9. When st_upd_en_i == 0, upd_store_i MUST strictly invalidate
                    if (!$past(rst_i) &&
                        $past(valid_q[f_idx_w]) &&
                        $past(upd_store_i) && !$past(st_upd_en_i) &&
                        ($past(upd_bank_c) == BANK_ID_VEC) &&
                        ($past(f_pa_w) == $past(upd_line_c)) &&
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
