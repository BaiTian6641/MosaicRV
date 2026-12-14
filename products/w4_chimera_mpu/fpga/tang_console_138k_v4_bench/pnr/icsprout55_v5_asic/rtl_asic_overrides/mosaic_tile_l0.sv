// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-04 + MP-06 + Wave 11B + Wave 14A-1: Clean-only Tile-L0 Sector
// Buffer with Reset-Free 1D `$mem_v2` SRAM Sub-Banks & Hybrid Hard-DTCM Partition.
//
// Properties enforced:
//   * Legacy mode (`BANKED_EN = 0`, W1/W1.5/W2/W4-MCU / p0..p3 bit-exact):
//     1D reset-free 512b line data SRAM (`data_mem_q[LINES]`, 2R1W) + per-way
//     1D reset-free packed tag+domain SRAMs (`g_way_tag[w].way_tag_q[SETS]`,
//     4R1W) written in clock-only `always_ff @(posedge clk_i)` blocks with
//     single-port byte-enabled write/scrub arbitration and set-indexed
//     invalidation (`0` bulk reset muxes, `0` CAM arrays, `0` `$mod`/`$div`).
//   * Wave 11B + 14A-1 Banked mode (`BANKED_EN = 1`, W4..W10):
//     2 or 4 independent XOR-hashed banks (`mosaic_tile_l0_bank`), each with an
//     unreset 1R1W synchronous data SRAM (`SYNC_DATA_RD = 1`) + per-way 1D
//     packed tag SRAMs (3R1W) with 0-wait-cycle tag hit, dual parallel L1D fill
//     ports (`fill_*` + `fill2_*`), shared-line dual-hit read, and single-port
//     byte-exact committed-store update-on-hit (`st_upd_en_i`).
//   * Optional Hybrid Hard-DTCM Partition (`ENABLE_DTCM_MODE = 1`, default `0`):
//     Reserves top `DTCM_WAYS` ways (default half of `WAYS`) as deterministic
//     direct-mapped Hard-DTCM within `DTCM_BASE_PA` (zero cache eviction,
//     0-wait deterministic hit, full coherence & zero-scrub security).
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
// Pedagogical Design Notes (Wave 15A-3 — UW-Madison ECE 551 + ECE 552):
//   1. Original Bottleneck (`298.5 MHz` N45 / `67.3 MHz` Sky130HD on 4-bank 64x4):
//      Every lookup compared a 157-bit tag word (`pa_line`, `line_inst_gen`,
//      `line_ver`, PLUS 67 bits of low-frequency context metadata: `asid`, `vmid`,
//      `priv`, `virt`, `perm_gen`, `owner_gen`, `hart_id`) across all 4 ways in
//      parallel, inflating tag SRAMs to 20 macros and widening every hit tree.
//   2. Why Synthesis / P&R Cannot Factor This Automatically (ECE 551):
//      Synthesis sees 67 stored bits per way inside `$mem_v2` arrays and cannot
//      deduce the microarchitectural invariant that all resident lines share a
//      single active security context between rare privilege/ASID/VMID changes.
//   3. State Factorization via 1-Cycle Context Flash-Invalidate (ECE 551/552):
//      Factoring the 67-bit context into a single per-bank `active_ctx_q` FF
//      register shrinks each way tag from 157b -> 90b (`pa_line`, `line_inst_gen`,
//      `line_ver`), cuts 4-bank SRAM macros `20m -> 8m`, and pairs with
//      replicated per-bank offset FFs (`r0_off_b_q`/`r1_off_b_q`) and 4b/28b
//      carry-select perf counters to simultaneously boost Fmax (`298.5 -> 508.2`
//      MHz N45 `+70.3%`, `67.3 -> 118.2` MHz Sky130HD `+75.6%`) AND cut area
//      (`-21.4%` kGE, `-40.0%` FFs) with ZERO extra lookup latency.
//   4. Security & Flush Contract:
//      On any lookup context mismatch (`req_ctx_i != active_ctx_q`), lookup hits
//      are forced to 0 immediately; on a clean fill under a new context, all
//      resident `valid_q` bits flash-invalidate in 1 cycle (respecting pinned
//      entries and committed-vs-speculative eviction rules, with zero-scrub
//      pending flags set) before updating `active_ctx_q`. Formally proved across
//      `4/4` `formal/tile_l0_security.sby` k-induction tasks + `9/9` mutants.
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
    parameter int unsigned SETS             = 16,
    parameter int unsigned WAYS             = 2,
    parameter int unsigned LINES_PER_PAGE   = 1,
    parameter bit          BANKED_EN        = 1'b0,
    parameter bit          SYNC_DATA_RD     = 1'b0,
    parameter int unsigned NUM_BANKS        = 2,
    parameter bit          ENABLE_DTCM_MODE    = 1'b0,
    parameter int unsigned DTCM_WAYS           = 0,
    parameter logic [63:0] DTCM_BASE_PA        = 64'h0000_0000_2000_0000,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0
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
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [51:0]  inv_page_ppn_i         = 52'd0,
    /* verilator lint_on UNUSEDSIGNAL */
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
    output logic [31:0]  evict_refused_ctr_o,
    // [R2-A0-P1-01]: Zero-overhead MBIST collar across 8x 32x128b Tile-L0 ECOS SRAMs
    input  logic         mbist_en_i   = 1'b0,
    input  logic         mbist_we_i   = 1'b0,
    input  logic [2:0]   mbist_sel_i  = 3'd0, // [2]=bank(0..1), [1:0]=slice(0..3)
    input  logic [4:0]   mbist_addr_i = 5'd0,
    input  logic [127:0] mbist_din_i  = 128'd0,
    output logic [127:0] mbist_dout_o
`ifdef MOSAIC_TILE_L0_OPT_PORTS
    , output logic [((NUM_BANKS >= 4) ? 15 : 7):0] sram_active_slices_o
    , output logic [1:0]                           l0_hit_suppress_l1d_o
    , output logic [((NUM_BANKS >= 4) ? 3 : 1):0]  bank_1rw_conflict_o
`endif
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
    // Generate Mode 0: Legacy Monolithic Path (W1/W1.5/W2/W4-MCU 100% Cycle-Exact)
    // Wave 14A-1: Reset-free 1D 512b data SRAM (2R1W) + per-way 1D packed
    // tag+domain SRAMs (4R1W) + set-indexed invalidation + optional Hard-DTCM.
    // =========================================================================
    generate
        if (!BANKED_EN) begin : g_legacy
            /* verilator lint_off UNUSEDSIGNAL */
            wire unused_mbist_leg_w = &{1'b0, mbist_en_i, mbist_we_i, mbist_sel_i, mbist_addr_i, mbist_din_i};
            /* verilator lint_on UNUSEDSIGNAL */
            assign mbist_dout_o = 128'd0;
            localparam int unsigned SET_W          = (SETS <= 1) ? 1 : $clog2(SETS);
            localparam int unsigned WAY_W          = (WAYS <= 1) ? 1 : $clog2(WAYS);
            localparam int unsigned LINES          = SETS * WAYS;
            localparam int unsigned IDX_W          = (LINES <= 1) ? 1 : $clog2(LINES);
            localparam int unsigned SUB_W          = ((LINES_PER_PAGE > 1) && (SET_W >= 4)) ? 2 : 0;
            localparam int unsigned PPN_SET_W      = SET_W - SUB_W;
            localparam int unsigned LPP_PER_SET_R  = (LINES_PER_PAGE <= 1) ? 1
                                                   : ((LINES_PER_PAGE + (1 << SUB_W) - 1) >> SUB_W);
            localparam int unsigned LPP_PER_SET    = (LPP_PER_SET_R > WAYS) ? WAYS : LPP_PER_SET_R;
            localparam int unsigned LPP_CNT_W      = $clog2(WAYS + 1);

            // Hybrid Hard-DTCM way partition parameters (0 extra gates when ENABLE_DTCM_MODE=0)
            localparam int unsigned DTCM_W_REQ     = (DTCM_WAYS == 0) ? ((WAYS >= 2) ? (WAYS / 2) : 1) : DTCM_WAYS;
            localparam int unsigned DTCM_W_EFF     = ENABLE_DTCM_MODE
                                                   ? ((DTCM_W_REQ > WAYS) ? WAYS : DTCM_W_REQ)
                                                   : 0;
            localparam int unsigned CACHE_WAYS     = WAYS - DTCM_W_EFF;
            localparam int unsigned DTCM_WAY_LO    = CACHE_WAYS;
            localparam int unsigned DTCM_W_SAFE    = (DTCM_W_EFF < 1) ? 1 : DTCM_W_EFF;
            localparam int unsigned DTCM_WAY_W     = (DTCM_W_SAFE <= 1) ? 1 : $clog2(DTCM_W_SAFE);
            localparam int unsigned DTCM_SET_W     = (SETS <= 1) ? 0 : SET_W;
            localparam int unsigned DTCM_WAY_SH    = (DTCM_W_SAFE <= 1) ? 0 : DTCM_WAY_W;
            localparam int unsigned DTCM_WIN_W     = 6 + DTCM_SET_W + DTCM_WAY_SH;

            // -----------------------------------------------------------------
            // Compact Resettable Control State
            // -----------------------------------------------------------------
            logic [LINES-1:0] valid_q;
            logic [3:0]       sector_valid_q [0:LINES-1];
            logic [LINES-1:0] spec_q;
            logic [LINES-1:0] scrub_pend_q;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [LINES-1:0] sram_clean_q;
            logic [SETS-1:0]  plru_q;
            logic [WAY_W-1:0] rr_q           [0:SETS-1];
            /* verilator lint_on UNUSEDSIGNAL */
            logic [IDX_W-1:0] scrub_ptr_q;
            logic [SET_W-1:0] last_spec_set_q;

            // Wave 15A-3: Active context register + 1-cycle Flash-Invalidate
            // Strips 67b context metadata ({perm[66:51], asid[50:35], owner[34:19],
            // hart[18:17], priv[16:15], virt[14], vmid[13:0]}) out of per-way SRAMs
            // and parallel tag comparators.
            /* verilator lint_off UNUSEDPARAM */
            localparam int unsigned CTX_VMID_LO  = 0;   // [13:0]  14b
            localparam int unsigned CTX_VIRT_BIT = 14;  // [14]     1b
            localparam int unsigned CTX_PRIV_LO  = 15;  // [16:15]  2b
            localparam int unsigned CTX_HART_LO  = 17;  // [18:17]  2b
            localparam int unsigned CTX_OWN_LO   = 19;  // [34:19] 16b
            localparam int unsigned CTX_ASID_LO  = 35;  // [50:35] 16b
            localparam int unsigned CTX_PERM_LO  = 51;  // [66:51] 16b
            /* verilator lint_on UNUSEDPARAM */
            localparam int unsigned CTX_W        = 67;

            logic [CTX_W-1:0] active_ctx_q;
            logic             active_ctx_v_q;
            logic [CTX_W-1:0] req_ctx_c, req2_ctx_c, fill_ctx_c;
            logic             req_ctx_match_c, req2_ctx_match_c;
            logic             fill_ctx_match_c, fill_ctx_diff_c;

            assign req_ctx_c  = {req_perm_gen_i,  req_asid_i,  req_owner_gen_i,  req_hart_id_i,  req_priv_i,  req_virt_i,  req_vmid_i};
            assign req2_ctx_c = {req2_perm_gen_i, req2_asid_i, req2_owner_gen_i, req2_hart_id_i, req2_priv_i, req2_virt_i, req2_vmid_i};
            assign fill_ctx_c = {fill_perm_gen_i, fill_asid_i, fill_owner_gen_i, fill_hart_id_i, fill_priv_i, fill_virt_i, fill_vmid_i};
            assign req_ctx_match_c  = active_ctx_v_q &&
                                      (MUT_CROSS_PRIV_HIT
                                       ? (req_ctx_c[CTX_W-1:19] == active_ctx_q[CTX_W-1:19])
                                       : (req_ctx_c == active_ctx_q));
            assign req2_ctx_match_c = active_ctx_v_q &&
                                      (MUT_CROSS_PRIV_HIT
                                       ? (req2_ctx_c[CTX_W-1:19] == active_ctx_q[CTX_W-1:19])
                                       : (req2_ctx_c == active_ctx_q));
            assign fill_ctx_match_c = active_ctx_v_q && (fill_ctx_c == active_ctx_q);
            assign fill_ctx_diff_c  = active_ctx_v_q && (|valid_q) && !fill_ctx_match_c;

            // -----------------------------------------------------------------
            // Unreset Bulk 1D Per-Sector Data SRAMs (4x 128b sub-banks, 2R1W)
            // -----------------------------------------------------------------
            (* ram_style = "block" *) logic [127:0] data_sec0_q [0:LINES-1];
            (* ram_style = "block" *) logic [127:0] data_sec1_q [0:LINES-1];
            (* ram_style = "block" *) logic [127:0] data_sec2_q [0:LINES-1];
            (* ram_style = "block" *) logic [127:0] data_sec3_q [0:LINES-1];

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
            logic [SET_W-1:0] store_set_c, upd_set_c, amo_set_c, snoop_set_c, cmo_set_c, l1_evict_set_c;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [SET_W-1:0] inv_page_set_c;
            /* verilator lint_on UNUSEDSIGNAL */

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

            // Optional Hard-DTCM window detection & deterministic way index
            logic             req_is_dtcm_c, req2_is_dtcm_c, fill_is_dtcm_c;
            logic             store_is_dtcm_c, upd_is_dtcm_c, amo_is_dtcm_c;
            logic             snoop_is_dtcm_c, cmo_is_dtcm_c, l1_evict_is_dtcm_c;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [WAY_W-1:0] req_dtcm_way_c, req2_dtcm_way_c, fill_dtcm_way_c;
            /* verilator lint_on UNUSEDSIGNAL */

            if (ENABLE_DTCM_MODE) begin : g_dtcm_decode
                assign req_is_dtcm_c      = (req_pa_i[63:DTCM_WIN_W]          == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign req2_is_dtcm_c     = (req2_pa_i[63:DTCM_WIN_W]         == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign fill_is_dtcm_c     = (fill_pa_i[63:DTCM_WIN_W]         == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign store_is_dtcm_c    = (inv_store_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign upd_is_dtcm_c      = (upd_store_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign amo_is_dtcm_c      = (inv_amo_pa_i[63:DTCM_WIN_W]      == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign snoop_is_dtcm_c    = (inv_snoop_pa_i[63:DTCM_WIN_W]    == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign cmo_is_dtcm_c      = (inv_cmo_pa_i[63:DTCM_WIN_W]      == DTCM_BASE_PA[63:DTCM_WIN_W]);
                assign l1_evict_is_dtcm_c = (inv_l1_evict_pa_i[63:DTCM_WIN_W] == DTCM_BASE_PA[63:DTCM_WIN_W]);

                if (DTCM_W_EFF <= 1) begin : g_dtcm_way1
                    assign req_dtcm_way_c  = WAY_W'(DTCM_WAY_LO);
                    assign req2_dtcm_way_c = WAY_W'(DTCM_WAY_LO);
                    assign fill_dtcm_way_c = WAY_W'(DTCM_WAY_LO);
                end else begin : g_dtcm_wayn
                    assign req_dtcm_way_c  = WAY_W'(DTCM_WAY_LO) +
                                             WAY_W'(req_pa_i[(6 + DTCM_SET_W) +: DTCM_WAY_W]);
                    assign req2_dtcm_way_c = WAY_W'(DTCM_WAY_LO) +
                                             WAY_W'(req2_pa_i[(6 + DTCM_SET_W) +: DTCM_WAY_W]);
                    assign fill_dtcm_way_c = WAY_W'(DTCM_WAY_LO) +
                                             WAY_W'(fill_pa_i[(6 + DTCM_SET_W) +: DTCM_WAY_W]);
                end
            end else begin : g_dtcm_off
                assign req_is_dtcm_c      = 1'b0;
                assign req2_is_dtcm_c     = 1'b0;
                assign fill_is_dtcm_c     = 1'b0;
                assign store_is_dtcm_c    = 1'b0;
                assign upd_is_dtcm_c      = 1'b0;
                assign amo_is_dtcm_c      = 1'b0;
                assign snoop_is_dtcm_c    = 1'b0;
                assign cmo_is_dtcm_c      = 1'b0;
                assign l1_evict_is_dtcm_c = 1'b0;
                assign req_dtcm_way_c     = {WAY_W{1'b0}};
                assign req2_dtcm_way_c    = {WAY_W{1'b0}};
                assign fill_dtcm_way_c    = {WAY_W{1'b0}};
            end

            // Set index computation (shared across lookup0/1, fill, and set-indexed inv)
            if (SETS <= 1) begin : g_set_single
                assign req_set_c      = {SET_W{1'b0}};
                assign req2_set_c     = {SET_W{1'b0}};
                assign fill_set_c     = {SET_W{1'b0}};
                assign store_set_c    = {SET_W{1'b0}};
                assign upd_set_c      = {SET_W{1'b0}};
                assign amo_set_c      = {SET_W{1'b0}};
                assign snoop_set_c    = {SET_W{1'b0}};
                assign cmo_set_c      = {SET_W{1'b0}};
                assign l1_evict_set_c = {SET_W{1'b0}};
                assign inv_page_set_c = {SET_W{1'b0}};
            end else if (SUB_W == 0) begin : g_set_strict
                assign req_set_c      = (page_mode_i && !req_is_dtcm_c)      ? req_pa_i[12 +: SET_W]          : req_pa_i[6 +: SET_W];
                assign req2_set_c     = (page_mode_i && !req2_is_dtcm_c)     ? req2_pa_i[12 +: SET_W]         : req2_pa_i[6 +: SET_W];
                assign fill_set_c     = (page_mode_i && !fill_is_dtcm_c)     ? fill_pa_i[12 +: SET_W]         : fill_pa_i[6 +: SET_W];
                assign store_set_c    = (page_mode_i && !store_is_dtcm_c)    ? inv_store_pa_i[12 +: SET_W]    : inv_store_pa_i[6 +: SET_W];
                assign upd_set_c      = (page_mode_i && !upd_is_dtcm_c)      ? upd_store_pa_i[12 +: SET_W]    : upd_store_pa_i[6 +: SET_W];
                assign amo_set_c      = (page_mode_i && !amo_is_dtcm_c)      ? inv_amo_pa_i[12 +: SET_W]      : inv_amo_pa_i[6 +: SET_W];
                assign snoop_set_c    = (page_mode_i && !snoop_is_dtcm_c)    ? inv_snoop_pa_i[12 +: SET_W]    : inv_snoop_pa_i[6 +: SET_W];
                assign cmo_set_c      = (page_mode_i && !cmo_is_dtcm_c)      ? inv_cmo_pa_i[12 +: SET_W]      : inv_cmo_pa_i[6 +: SET_W];
                assign l1_evict_set_c = (page_mode_i && !l1_evict_is_dtcm_c) ? inv_l1_evict_pa_i[12 +: SET_W] : inv_l1_evict_pa_i[6 +: SET_W];
                assign inv_page_set_c = inv_page_ppn_i[0 +: SET_W];
            end else begin : g_set_sub
                assign req_set_c      = (page_mode_i && !req_is_dtcm_c)
                                      ? {req_pa_i[12 +: PPN_SET_W], req_pa_i[6 +: SUB_W]}
                                      : req_pa_i[6 +: SET_W];
                assign req2_set_c     = (page_mode_i && !req2_is_dtcm_c)
                                      ? {req2_pa_i[12 +: PPN_SET_W], req2_pa_i[6 +: SUB_W]}
                                      : req2_pa_i[6 +: SET_W];
                assign fill_set_c     = (page_mode_i && !fill_is_dtcm_c)
                                      ? {fill_pa_i[12 +: PPN_SET_W], fill_pa_i[6 +: SUB_W]}
                                      : fill_pa_i[6 +: SET_W];
                assign store_set_c    = (page_mode_i && !store_is_dtcm_c)
                                      ? {inv_store_pa_i[12 +: PPN_SET_W], inv_store_pa_i[6 +: SUB_W]}
                                      : inv_store_pa_i[6 +: SET_W];
                assign upd_set_c      = (page_mode_i && !upd_is_dtcm_c)
                                      ? {upd_store_pa_i[12 +: PPN_SET_W], upd_store_pa_i[6 +: SUB_W]}
                                      : upd_store_pa_i[6 +: SET_W];
                assign amo_set_c      = (page_mode_i && !amo_is_dtcm_c)
                                      ? {inv_amo_pa_i[12 +: PPN_SET_W], inv_amo_pa_i[6 +: SUB_W]}
                                      : inv_amo_pa_i[6 +: SET_W];
                assign snoop_set_c    = (page_mode_i && !snoop_is_dtcm_c)
                                      ? {inv_snoop_pa_i[12 +: PPN_SET_W], inv_snoop_pa_i[6 +: SUB_W]}
                                      : inv_snoop_pa_i[6 +: SET_W];
                assign cmo_set_c      = (page_mode_i && !cmo_is_dtcm_c)
                                      ? {inv_cmo_pa_i[12 +: PPN_SET_W], inv_cmo_pa_i[6 +: SUB_W]}
                                      : inv_cmo_pa_i[6 +: SET_W];
                assign l1_evict_set_c = (page_mode_i && !l1_evict_is_dtcm_c)
                                      ? {inv_l1_evict_pa_i[12 +: PPN_SET_W], inv_l1_evict_pa_i[6 +: SUB_W]}
                                      : inv_l1_evict_pa_i[6 +: SET_W];
                assign inv_page_set_c = {inv_page_ppn_i[0 +: PPN_SET_W], {SUB_W{1'b0}}};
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

            // -----------------------------------------------------------------
            // Set-Indexed Invalidation Probe Address (2:1 mux, RD=4 on way_tag_q)
            // Exact tag probe serves `eff_upd_store_c` (in-place byte update) and
            // `inv_page_i` (SUB_W==0); rare line invalidations flush their exact
            // 1 set via `valid_q` with zero tag reads and zero CAM explosion.
            // -----------------------------------------------------------------
            logic [SET_W-1:0] inv_probe_set_c;
            assign inv_probe_set_c = eff_upd_store_c ? upd_set_c : inv_page_set_c;

            // -----------------------------------------------------------------
            // 3-Bank Compact Way-Grouped 1D Unreset Tag SRAMs (Wave 15A-3):
            //   - pa_sram_q   : WAYS * 58b (PA line tags, RD=4, WR=1)
            //   - igen_sram_q : WAYS * 16b (line_inst_gen, RD=3, WR=1)
            //   - ver_sram_q  : WAYS * 16b (line_ver,      RD=3, WR=1)
            // 4 legacy per-way context SRAMs (perm/asid/own/dom) are replaced
            // by 1 active context register + 1-cycle Flash-Invalidate.
            // -----------------------------------------------------------------
            localparam int unsigned PA_W  = 58;

            logic             fill_ok_c;
            logic [WAY_W-1:0] fill_way_c;

            logic [SET_W-1:0] dbg_set_full_c;
            logic [WAY_W-1:0] dbg_way_full_c;

            /* verilator lint_off UNUSEDSIGNAL */
            logic [5:0] dbg_set_cat_c;
            logic [1:0] dbg_way_cat_c;
            /* verilator lint_on UNUSEDSIGNAL */
            assign dbg_set_cat_c  = {dbg_set_hi_i, dbg_set_i};
            assign dbg_way_cat_c  = {dbg_way_hi_i, dbg_way_i};
            assign dbg_set_full_c = (SETS <= 1) ? {SET_W{1'b0}} : dbg_set_cat_c[SET_W-1:0];
            assign dbg_way_full_c = (WAYS <= 1) ? {WAY_W{1'b0}} : dbg_way_cat_c[WAY_W-1:0];

`ifdef FORMAL
            (* anyconst *) logic [3:0] f_sym_set;
            (* anyconst *) logic [1:0] f_sym_sec;
            (* anyconst *) logic [2:0] f_sym_byte;
`endif

            logic [(WAYS*PA_W)-1:0]  req_pa_row_w,   req2_pa_row_w,   fill_pa_row_w,   inv_pa_row_w;
            logic [(WAYS*16)-1:0]    req_igen_row_w, req2_igen_row_w, fill_igen_row_w;
            logic [(WAYS*16)-1:0]    req_ver_row_w,  req2_ver_row_w,  fill_ver_row_w;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [(WAYS*PA_W)-1:0]  dbg_pa_row_w;
            logic [(WAYS*16)-1:0]    dbg_igen_row_w;
            logic [(WAYS*16)-1:0]    dbg_ver_row_w;
            /* verilator lint_on UNUSEDSIGNAL */
`ifdef FORMAL
            logic [(WAYS*PA_W)-1:0]  f_sym_pa_row_w;
            logic [(WAYS*16)-1:0]    f_sym_igen_row_w;
            logic [(WAYS*16)-1:0]    f_sym_ver_row_w;
`endif

            if (SETS <= 1) begin : g_tag_single
                logic [(WAYS*PA_W)-1:0]  pa_tag_r;
                logic [(WAYS*16)-1:0]    igen_tag_r;
                logic [(WAYS*16)-1:0]    ver_tag_r;

                always_ff @(posedge clk_i) begin : way_tag_sram_ff
                    if (fill_ok_c) begin
                        for (int unsigned w = 0; w < WAYS; w++) begin
                            if ((WAYS == 1) || (fill_way_c == w[WAY_W-1:0])) begin
                                pa_tag_r[w * PA_W    +: PA_W]   <= fill_pa_line_c;
                                igen_tag_r[w * 16    +: 16]     <= fill_line_inst_gen_i;
                                ver_tag_r[w * 16     +: 16]     <= fill_line_ver_i;
                            end
                        end
                    end
                end
                assign req_pa_row_w    = pa_tag_r;
                assign req2_pa_row_w   = pa_tag_r;
                assign fill_pa_row_w   = pa_tag_r;
                assign inv_pa_row_w    = pa_tag_r;
                assign req_igen_row_w  = igen_tag_r;
                assign req2_igen_row_w = igen_tag_r;
                assign fill_igen_row_w = igen_tag_r;
                assign req_ver_row_w   = ver_tag_r;
                assign req2_ver_row_w  = ver_tag_r;
                assign fill_ver_row_w  = ver_tag_r;
`ifdef SYNTHESIS
                assign dbg_pa_row_w    = {(WAYS*PA_W){1'b0}};
                assign dbg_igen_row_w  = {(WAYS*16){1'b0}};
                assign dbg_ver_row_w   = {(WAYS*16){1'b0}};
`else
                assign dbg_pa_row_w    = pa_tag_r;
                assign dbg_igen_row_w  = igen_tag_r;
                assign dbg_ver_row_w   = ver_tag_r;
`endif
`ifdef FORMAL
                assign f_sym_pa_row_w   = pa_tag_r;
                assign f_sym_igen_row_w = igen_tag_r;
                assign f_sym_ver_row_w  = ver_tag_r;
`endif
            end else begin : g_tag_arr
                (* ram_style = "block" *) logic [(WAYS*PA_W)-1:0]  pa_sram_q   [0:SETS-1];
                (* ram_style = "block" *) logic [(WAYS*16)-1:0]    igen_sram_q [0:SETS-1];
                (* ram_style = "block" *) logic [(WAYS*16)-1:0]    ver_sram_q  [0:SETS-1];

                always_ff @(posedge clk_i) begin : way_tag_sram_ff
                    if (fill_ok_c) begin
                        for (int unsigned w = 0; w < WAYS; w++) begin
                            if ((WAYS == 1) || (fill_way_c == w[WAY_W-1:0])) begin
                                pa_sram_q[fill_set_c][w * PA_W    +: PA_W]   <= fill_pa_line_c;
                                igen_sram_q[fill_set_c][w * 16    +: 16]     <= fill_line_inst_gen_i;
                                ver_sram_q[fill_set_c][w * 16     +: 16]     <= fill_line_ver_i;
                            end
                        end
                    end
                end
                assign req_pa_row_w    = pa_sram_q[req_set_c];
                assign req2_pa_row_w   = pa_sram_q[req2_set_c];
                assign fill_pa_row_w   = pa_sram_q[fill_set_c];
                assign inv_pa_row_w    = pa_sram_q[inv_probe_set_c];
                assign req_igen_row_w  = igen_sram_q[req_set_c];
                assign req2_igen_row_w = igen_sram_q[req2_set_c];
                assign fill_igen_row_w = igen_sram_q[fill_set_c];
                assign req_ver_row_w   = ver_sram_q[req_set_c];
                assign req2_ver_row_w  = ver_sram_q[req2_set_c];
                assign fill_ver_row_w  = ver_sram_q[fill_set_c];
`ifdef SYNTHESIS
                assign dbg_pa_row_w    = {(WAYS*PA_W){1'b0}};
                assign dbg_igen_row_w  = {(WAYS*16){1'b0}};
                assign dbg_ver_row_w   = {(WAYS*16){1'b0}};
`else
                assign dbg_pa_row_w    = pa_sram_q[dbg_set_full_c];
                assign dbg_igen_row_w  = igen_sram_q[dbg_set_full_c];
                assign dbg_ver_row_w   = ver_sram_q[dbg_set_full_c];
`endif
`ifdef FORMAL
                assign f_sym_pa_row_w   = pa_sram_q[SET_W'(f_sym_set)];
                assign f_sym_igen_row_w = igen_sram_q[SET_W'(f_sym_set)];
                assign f_sym_ver_row_w  = ver_sram_q[SET_W'(f_sym_set)];
`endif
            end

            // -----------------------------------------------------------------
            // Set-Indexed Invalidation & Single-Port Store-Update Mask Generation
            // -----------------------------------------------------------------
            logic [LINES-1:0] inv_entry_mask_base_c;
            logic [LINES-1:0] inv_entry_mask_c;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [LINES-1:0] upd_entry_mask_c;
            /* verilator lint_on UNUSEDSIGNAL */
            logic [SETS-1:0]  set_flush_c;
            logic [WAYS-1:0]  probe_inv_c;
            logic             upd_fire_c;
            logic [IDX_W-1:0] upd_target_idx_c;
            logic             eff_inv_ctx_c;

            assign eff_inv_ctx_c = inv_context_i &&
                                   (!inv_context_by_asid_i ||
                                    (active_ctx_v_q && (active_ctx_q[CTX_ASID_LO +: 16] == inv_context_asid_i)));

            logic [SETS-1:0]  inv_page_set_flush_c;
            if (SETS <= 1) begin : g_invp_single
                assign inv_page_set_flush_c = inv_page_i ? 1'b1 : 1'b0;
            end else if (SUB_W == 0) begin : g_invp_strict
                always_comb begin : invp_strict_comb
                    inv_page_set_flush_c = {SETS{1'b0}};
                    for (int unsigned s = 0; s < SETS; s++) begin
                        if (inv_page_i) begin
                            if (!page_mode_i || ENABLE_DTCM_MODE) begin
                                inv_page_set_flush_c[s] = 1'b1;
                            end else if (eff_upd_store_c && (s[SET_W-1:0] == inv_page_set_c)) begin
                                inv_page_set_flush_c[s] = 1'b1;
                            end
                        end
                    end
                end
            end else begin : g_invp_sub
                always_comb begin : invp_sub_comb
                    inv_page_set_flush_c = {SETS{1'b0}};
                    for (int unsigned s = 0; s < SETS; s++) begin
                        if (inv_page_i) begin
                            if (!page_mode_i || ENABLE_DTCM_MODE) begin
                                inv_page_set_flush_c[s] = 1'b1;
                            end else if (s[SUB_W +: PPN_SET_W] == inv_page_ppn_i[0 +: PPN_SET_W]) begin
                                inv_page_set_flush_c[s] = 1'b1;
                            end
                        end
                    end
                end
            end

            always_comb begin : inv_mask_comb
                logic [WAYS-1:0]  probe_inv_v;
                logic [WAYS-1:0]  probe_upd_v;
                logic             upd_seen1_v, upd_multi_v;
                logic [IDX_W-1:0] upd_idx_v;
                logic [SETS-1:0]  set_flush_v;
                logic [57:0]      tag_pa_v;
                logic [IDX_W-1:0] p_idx_v, idx_v;
                logic             exact_inv_page_v;

                inv_entry_mask_base_c = {LINES{1'b0}};
                upd_entry_mask_c      = {LINES{1'b0}};
                probe_inv_v           = {WAYS{1'b0}};
                probe_upd_v           = {WAYS{1'b0}};
                upd_seen1_v           = 1'b0;
                upd_multi_v           = 1'b0;
                upd_idx_v             = {IDX_W{1'b0}};
                set_flush_v           = {SETS{1'b0}};
                tag_pa_v              = 58'd0;
                p_idx_v               = {IDX_W{1'b0}};
                idx_v                 = {IDX_W{1'b0}};

                exact_inv_page_v = inv_page_i && page_mode_i && (SUB_W == 0) &&
                                   !ENABLE_DTCM_MODE && (SETS > 1) && !eff_upd_store_c;

                for (int unsigned s = 0; s < SETS; s++) begin
                    set_flush_v[s] =
                        inv_all_i ||
                        eff_inv_ctx_c ||
                        inv_page_set_flush_c[s] ||
                        (eff_inv_store_c  && (s[SET_W-1:0] == store_set_c)) ||
                        (eff_upd_as_inv_c && (s[SET_W-1:0] == upd_set_c)) ||
                        (inv_amo_i        && (s[SET_W-1:0] == amo_set_c)) ||
                        (eff_inv_snoop_c  && (s[SET_W-1:0] == snoop_set_c)) ||
                        (inv_cmo_i        && (s[SET_W-1:0] == cmo_set_c)) ||
                        (inv_l1_evict_i   && (s[SET_W-1:0] == l1_evict_set_c));
                end
                set_flush_c = set_flush_v;

                for (int unsigned w = 0; w < WAYS; w++) begin
                    p_idx_v  = (WAYS == 1) ? IDX_W'(inv_probe_set_c) : {inv_probe_set_c, w[WAY_W-1:0]};
                    tag_pa_v = inv_pa_row_w[w * PA_W +: PA_W];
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

                for (int unsigned s = 0; s < SETS; s++) begin
                    for (int unsigned w = 0; w < WAYS; w++) begin
                        idx_v = (WAYS == 1) ? IDX_W'(s[SET_W-1:0]) : {s[SET_W-1:0], w[WAY_W-1:0]};
                        if (valid_q[idx_v]) begin
                            if (set_flush_v[s] || (spec_squash_i && spec_q[idx_v])) begin
                                inv_entry_mask_base_c[idx_v] = 1'b1;
                            end else if (s[SET_W-1:0] == inv_probe_set_c) begin
                                if (probe_inv_v[w] || (upd_multi_v && probe_upd_v[w])) begin
                                    inv_entry_mask_base_c[idx_v] = 1'b1;
                                end else if (probe_upd_v[w]) begin
                                    upd_entry_mask_c[idx_v] = 1'b1;
                                end
                            end
                        end
                    end
                end

                if (upd_multi_v) begin
                    probe_inv_c      = probe_inv_v | probe_upd_v;
                    upd_fire_c       = 1'b0;
                    upd_target_idx_c = {IDX_W{1'b0}};
                end else begin
                    probe_inv_c      = probe_inv_v;
                    upd_fire_c       = upd_seen1_v;
                    upd_target_idx_c = upd_idx_v;
                end
            end

            // Lookup hit & data read (Port 0 & Port 1; compact 90b/way + 1x 67b ctx!)
            logic [WAYS-1:0]  way_match_c, way_match2_c;
            logic [WAYS-1:0]  req_way_inv_base_c, req2_way_inv_base_c;
            logic             raw_hit_c, raw_hit2_c;
            logic [WAY_W-1:0] hit_way_c, hit2_way_c;
            logic [IDX_W-1:0] hit_idx_c, hit2_idx_c;
            logic [63:0]      hit_data_c, hit2_data_c;

            always_comb begin : lookup_comb
                logic             ver_ok_v, tag_ok_v, way_en_v;
                logic [IDX_W-1:0] r_idx_v;
                logic [WAY_W-1:0] hw_v;
                logic             found_v;
                logic             r_set_fl_v, r_is_probe_v;

                ver_ok_v           = 1'b0;
                tag_ok_v           = 1'b0;
                way_en_v           = 1'b0;
                r_idx_v            = {IDX_W{1'b0}};
                hw_v               = {WAY_W{1'b0}};
                found_v            = 1'b0;
                way_match_c        = {WAYS{1'b0}};
                req_way_inv_base_c = {WAYS{1'b0}};
                r_set_fl_v         = set_flush_c[req_set_c];
                r_is_probe_v       = (req_set_c == inv_probe_set_c);

                for (int unsigned w = 0; w < WAYS; w++) begin
                    r_idx_v = (WAYS == 1) ? IDX_W'(req_set_c) : {req_set_c, w[WAY_W-1:0]};
                    if (ENABLE_DTCM_MODE) begin
                        way_en_v = req_is_dtcm_c ? (w[WAY_W-1:0] == req_dtcm_way_c) : (w < CACHE_WAYS);
                    end else begin
                        way_en_v = 1'b1;
                    end
                    if (MUT_STALE_VER) begin
                        ver_ok_v = 1'b1;
                    end else begin
                        ver_ok_v = (req_igen_row_w[w * 16 +: 16] == req_line_inst_gen_i) &&
                                   (req_ver_row_w[w * 16  +: 16] == req_line_ver_i);
                    end
                    tag_ok_v = way_en_v &&
                               valid_q[r_idx_v] &&
                               req_ctx_match_c &&
                               (req_pa_row_w[w * PA_W +: PA_W] == req_pa_line_c) &&
                               ((sector_valid_q[r_idx_v] & req_sec_mask_c) == req_sec_mask_c) &&
                               ver_ok_v;
                    way_match_c[w]        = tag_ok_v && !req_cross_64b_c;
                    req_way_inv_base_c[w] = valid_q[r_idx_v] &&
                                            (r_set_fl_v ||
                                             (spec_squash_i && spec_q[r_idx_v]) ||
                                             (r_is_probe_v && probe_inv_c[w]));
                    if (!found_v && way_match_c[w]) begin
                        found_v = 1'b1;
                        hw_v    = w[WAY_W-1:0];
                    end
                end

                raw_hit_c = found_v;
                hit_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
                hit_idx_c = (WAYS == 1) ? IDX_W'(req_set_c) : {req_set_c, hit_way_c};
            end

            always_comb begin : lookup2_comb
                logic             ver_ok_v, tag_ok_v, way_en_v;
                logic [IDX_W-1:0] r_idx_v;
                logic [WAY_W-1:0] hw_v;
                logic             found_v;
                logic             r2_set_fl_v, r2_is_probe_v;

                ver_ok_v            = 1'b0;
                tag_ok_v            = 1'b0;
                way_en_v            = 1'b0;
                r_idx_v             = {IDX_W{1'b0}};
                hw_v                = {WAY_W{1'b0}};
                found_v             = 1'b0;
                way_match2_c        = {WAYS{1'b0}};
                req2_way_inv_base_c = {WAYS{1'b0}};
                r2_set_fl_v         = set_flush_c[req2_set_c];
                r2_is_probe_v       = (req2_set_c == inv_probe_set_c);

                for (int unsigned w = 0; w < WAYS; w++) begin
                    r_idx_v = (WAYS == 1) ? IDX_W'(req2_set_c) : {req2_set_c, w[WAY_W-1:0]};
                    if (ENABLE_DTCM_MODE) begin
                        way_en_v = req2_is_dtcm_c ? (w[WAY_W-1:0] == req2_dtcm_way_c) : (w < CACHE_WAYS);
                    end else begin
                        way_en_v = 1'b1;
                    end
                    if (MUT_STALE_VER) begin
                        ver_ok_v = 1'b1;
                    end else begin
                        ver_ok_v = (req2_igen_row_w[w * 16 +: 16] == req2_line_inst_gen_i) &&
                                   (req2_ver_row_w[w * 16  +: 16] == req2_line_ver_i);
                    end
                    tag_ok_v = way_en_v &&
                               valid_q[r_idx_v] &&
                               req2_ctx_match_c &&
                               (req2_pa_row_w[w * PA_W +: PA_W] == req2_pa_line_c) &&
                               ((sector_valid_q[r_idx_v] & req2_sec_mask_c) == req2_sec_mask_c) &&
                               ver_ok_v;
                    way_match2_c[w]        = tag_ok_v && !req2_cross_64b_c;
                    req2_way_inv_base_c[w] = valid_q[r_idx_v] &&
                                             (r2_set_fl_v ||
                                              (spec_squash_i && spec_q[r_idx_v]) ||
                                              (r2_is_probe_v && probe_inv_c[w]));
                    if (!found_v && way_match2_c[w]) begin
                        found_v = 1'b1;
                        hw_v    = w[WAY_W-1:0];
                    end
                end

                raw_hit2_c = found_v;
                hit2_way_c = found_v ? hw_v : ((WAYS == 2) ? WAY_W'(1'b1) : {WAY_W{1'b0}});
                hit2_idx_c = (WAYS == 1) ? IDX_W'(req2_set_c) : {req2_set_c, hit2_way_c};
            end

            // Wave 15A-3: 1-Cycle Context Flash-Invalidate decision (DAG, zero loop!)
            logic fill_base_ok_c;
            logic fill_ctx_spec_blk_c, fill_ctx_pin_blk_c, ctx_flash_inv_c;
            assign fill_base_ok_c = fill_valid_i && fill_clean_ok_i && (fill_conf_i >= 2'd2) &&
                                    (fill_sector_mask_i != 4'b0000) &&
                                    !inv_any_fill_c && !upd_fire_c &&
                                    (!ENABLE_DTCM_MODE || fill_is_dtcm_c || (CACHE_WAYS > 0));
            assign fill_ctx_spec_blk_c = !MUT_SPEC_EVICT_COMMITTED && fill_spec_i && (|(valid_q & ~spec_q));
            assign fill_ctx_pin_blk_c  = !MUT_IGNORE_PIN && req_valid_i && req_pin_i && !inv_any_req_c &&
                                         raw_hit_c && !req_way_inv_base_c[hit_way_c];
            assign ctx_flash_inv_c     = fill_base_ok_c && fill_ctx_diff_c &&
                                         !fill_ctx_spec_blk_c && !fill_ctx_pin_blk_c;
            assign inv_entry_mask_c    = ctx_flash_inv_c ? valid_q : inv_entry_mask_base_c;

            logic req_inv_blocked_c, req2_inv_blocked_c;
            assign req_inv_blocked_c  = inv_any_req_c  || req_way_inv_base_c[hit_way_c];
            assign req_hit_o          = req_valid_i && raw_hit_c && !req_inv_blocked_c;
            assign req_fallback_o     = req_valid_i && !req_hit_o;
            assign req_hit_way_o      = hit_way_c[0];

            assign req2_inv_blocked_c = inv_any_req2_c || req2_way_inv_base_c[hit2_way_c];
            assign req2_hit_o         = req2_valid_i && raw_hit2_c && !req2_inv_blocked_c;
            assign req2_fallback_o    = req2_valid_i && !req2_hit_o;
            assign req2_hit_way_o     = hit2_way_c[0];

            // Data SRAM read path (2R1W: 1 line read for Port 0 + 1 line read for Port 1)
            if (SYNC_DATA_RD) begin : g_legacy_sync_rd
                logic [511:0] sram_rline0_q, sram_rline1_q;
                logic         r0_valid_q, r1_valid_q;
                logic [5:0]   r0_off_q, r1_off_q;
                logic [1:0]   r0_size_q, r1_size_q;

                always_ff @(posedge clk_i) begin : legacy_sync_sram_rd_ff
                    if (req_hit_o)  sram_rline0_q <= {data_sec3_q[hit_idx_c],  data_sec2_q[hit_idx_c],  data_sec1_q[hit_idx_c],  data_sec0_q[hit_idx_c]};
                    if (req2_hit_o) sram_rline1_q <= {data_sec3_q[hit2_idx_c], data_sec2_q[hit2_idx_c], data_sec1_q[hit2_idx_c], data_sec0_q[hit2_idx_c]};
                end

                always_ff @(posedge clk_i) begin : legacy_sync_meta_ff
                    if (rst_i) begin
                        r0_valid_q <= 1'b0;
                        r0_off_q   <= 6'd0;
                        r0_size_q  <= 2'd0;
                        r1_valid_q <= 1'b0;
                        r1_off_q   <= 6'd0;
                        r1_size_q  <= 2'd0;
                    end else begin
                        r0_valid_q <= req_hit_o;
                        r0_off_q   <= req_pa_i[5:0];
                        r0_size_q  <= req_size_i;
                        r1_valid_q <= req2_hit_o;
                        r1_off_q   <= req2_pa_i[5:0];
                        r1_size_q  <= req2_size_i;
                    end
                end

                always_comb begin : legacy_sync_extract_comb
                    logic [2:0]   w0a, w0b, w1a, w1b;
                    logic [127:0] tw0, tw1;
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [127:0] sh0, sh1;
                    /* verilator lint_on UNUSEDSIGNAL */
                    w0a = r0_off_q[5:3];
                    w0b = (w0a == 3'd7) ? 3'd7 : (w0a + 3'd1);
                    tw0 = {sram_rline0_q[w0b * 64 +: 64], sram_rline0_q[w0a * 64 +: 64]};
                    sh0 = tw0 >> {r0_off_q[2:0], 3'b000};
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

                    w1a = r1_off_q[5:3];
                    w1b = (w1a == 3'd7) ? 3'd7 : (w1a + 3'd1);
                    tw1 = {sram_rline1_q[w1b * 64 +: 64], sram_rline1_q[w1a * 64 +: 64]};
                    sh1 = tw1 >> {r1_off_q[2:0], 3'b000};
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

                assign hit_data_c  = 64'd0;
                assign hit2_data_c = 64'd0;
                assign req_data_o  = 64'd0;
                assign req2_data_o = 64'd0;
            end else begin : g_legacy_comb_rd
                always_comb begin : legacy_comb_extract
                    logic [511:0] line0_v, line1_v;
                    logic [2:0]   w0a, w0b, w1a, w1b;
                    logic [127:0] tw0, tw1;
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [127:0] sh0, sh1;
                    /* verilator lint_on UNUSEDSIGNAL */

                    line0_v = {data_sec3_q[hit_idx_c], data_sec2_q[hit_idx_c], data_sec1_q[hit_idx_c], data_sec0_q[hit_idx_c]};
                    w0a     = req_pa_i[5:3];
                    w0b     = (w0a == 3'd7) ? 3'd7 : (w0a + 3'd1);
                    tw0     = {line0_v[w0b * 64 +: 64], line0_v[w0a * 64 +: 64]};
                    sh0     = tw0 >> {req_pa_i[2:0], 3'b000};
                    case (req_size_i)
                        2'd0:    hit_data_c = {56'd0, sh0[7:0]};
                        2'd1:    hit_data_c = {48'd0, sh0[15:0]};
                        2'd2:    hit_data_c = {32'd0, sh0[31:0]};
                        default: hit_data_c = sh0[63:0];
                    endcase

                    line1_v = {data_sec3_q[hit2_idx_c], data_sec2_q[hit2_idx_c], data_sec1_q[hit2_idx_c], data_sec0_q[hit2_idx_c]};
                    w1a     = req2_pa_i[5:3];
                    w1b     = (w1a == 3'd7) ? 3'd7 : (w1a + 3'd1);
                    tw1     = {line1_v[w1b * 64 +: 64], line1_v[w1a * 64 +: 64]};
                    sh1     = tw1 >> {req2_pa_i[2:0], 3'b000};
                    case (req2_size_i)
                        2'd0:    hit2_data_c = {56'd0, sh1[7:0]};
                        2'd1:    hit2_data_c = {48'd0, sh1[15:0]};
                        2'd2:    hit2_data_c = {32'd0, sh1[31:0]};
                        default: hit2_data_c = sh1[63:0];
                    endcase
                end

                assign req_data_o     = req_hit_o  ? hit_data_c  : 64'd0;
                assign req2_data_o    = req2_hit_o ? hit2_data_c : 64'd0;
                assign req_rdata_q_o  = 64'd0;
                assign req2_rdata_q_o = 64'd0;
            end

            // Fill victim selection & eviction-security gating.
            // Strict single write port: mandatory `upd_fire_c` takes priority over advisory fill.
            logic [WAYS-1:0]  fill_merge_c;
            logic [IDX_W-1:0] fill_target_idx_c;
            logic             fill_refuse_evict_c;
            logic             fill_evicts_c;

            always_comb begin : fill_decide_comb
                logic [WAYS-1:0]      merge_raw_v, same_page_v, f_way_inv_v;
                logic [WAYS-1:0]      way_free_v, way_pin_v, way_spblk_v, way_evict_v, way_elig_v;
                logic                 spec_conflict_v, merge_found_v, free_found_v;
                logic                 sp_found_v, ev_found_v, sp_spec_found_v;
                logic [WAY_W-1:0]     merge_w_v, free_w_v, sp_w_v, ev_w_v, sp_spec_w_v, vict_w_v, alt2_v;
                logic [LPP_CNT_W-1:0] sp_cnt_v;
                logic [IDX_W-1:0]     f_idx_v;
                logic [PA_W-1:0]      fpa_v;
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
                fpa_v           = {PA_W{1'b0}};
                f_set_fl_v      = set_flush_c[fill_set_c];
                f_is_probe_v    = (fill_set_c == inv_probe_set_c);

                for (int unsigned w = 0; w < WAYS; w++) begin
                    f_idx_v = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, w[WAY_W-1:0]};
                    fpa_v   = fill_pa_row_w[w * PA_W +: PA_W];

                    if (ENABLE_DTCM_MODE) begin
                        way_elig_v[w] = fill_is_dtcm_c ? (w[WAY_W-1:0] == fill_dtcm_way_c) : (w < CACHE_WAYS);
                    end else begin
                        way_elig_v[w] = 1'b1;
                    end

                    f_way_inv_v[w] = valid_q[f_idx_v] &&
                                     (ctx_flash_inv_c ||
                                      f_set_fl_v ||
                                      (spec_squash_i && spec_q[f_idx_v]) ||
                                      (f_is_probe_v && probe_inv_c[w]));

                    merge_raw_v[w] = way_elig_v[w] && valid_q[f_idx_v] && !f_way_inv_v[w] &&
                                     fill_ctx_match_c &&
                                     (fpa_v == fill_pa_line_c) &&
                                     (fill_igen_row_w[w * 16 +: 16] == fill_line_inst_gen_i) &&
                                     (fill_ver_row_w[w * 16  +: 16] == fill_line_ver_i);

                    if (!MUT_SPEC_EVICT_COMMITTED && fill_spec_i && merge_raw_v[w] && !spec_q[f_idx_v]) begin
                        spec_conflict_v = 1'b1;
                    end
                    fill_merge_c[w] = merge_raw_v[w] &&
                                      (!fill_spec_i || spec_q[f_idx_v] || MUT_SPEC_EVICT_COMMITTED);

                    same_page_v[w] = way_elig_v[w] && page_mode_i && !fill_is_dtcm_c &&
                                     valid_q[f_idx_v] && !f_way_inv_v[w] &&
                                     fill_ctx_match_c &&
                                     (fpa_v[57:6] == fill_ppn_c);
                    if (same_page_v[w]) sp_cnt_v = sp_cnt_v + LPP_CNT_W'(1);

                    way_free_v[w]  = way_elig_v[w] && (!valid_q[f_idx_v] || f_way_inv_v[w]);
                    way_pin_v[w]   = (!MUT_IGNORE_PIN && req_valid_i && req_pin_i && !inv_any_req_c &&
                                      !req_way_inv_base_c[w] && way_match_c[w] && (req_set_c == fill_set_c));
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

                if (fill_ctx_diff_c && (fill_ctx_spec_blk_c || fill_ctx_pin_blk_c)) begin
                    fill_way_c          = {WAY_W{1'b0}};
                    fill_refuse_evict_c = 1'b1;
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

                fill_ok_c         = fill_base_ok_c && !fill_refuse_evict_c;
                fill_target_idx_c = (WAYS == 1) ? IDX_W'(fill_set_c) : {fill_set_c, fill_way_c};
                fill_evicts_c     = fill_ok_c && !merge_found_v &&
                                    valid_q[fill_target_idx_c] && !f_way_inv_v[fill_way_c];
            end

            // Eviction tag readout reuses fill_pa_row_w / fill_igen_row_w (0 extra SRAM read ports!)
            logic [PA_W-1:0] evict_pa_c;
            logic [15:0]     evict_igen_c;
            assign evict_pa_c        = fill_pa_row_w[fill_way_c * PA_W +: PA_W];
            assign evict_igen_c      = fill_igen_row_w[fill_way_c * 16 +: 16];
            assign fill_installed_o  = fill_ok_c;
            assign fill_rejected_o   = fill_valid_i && !fill_ok_c;
            assign fill2_installed_o = 1'b0;
            assign fill2_rejected_o  = fill2_valid_i;
            assign evict_valid_o     = fill_evicts_c;
            assign evict_pa_line_o   = fill_evicts_c ? evict_pa_c       : 58'd0;
            assign evict_inst_gen_o  = fill_evicts_c ? evict_igen_c     : 16'd0;
            assign evict_ppn_o       = fill_evicts_c ? evict_pa_c[57:6] : 52'd0;
            assign evict_refused_o   = fill_base_ok_c && fill_refuse_evict_c;

            // -----------------------------------------------------------------
            // Single-Port Data SRAM Write Arbitration: upd_fire_c > fill_ok_c > scrub_fire_c
            // O(1) decoupled scrub selector: background pointer > spec_squash > probed set
            // -----------------------------------------------------------------
            logic             scrub_any_c, scrub_fire_c;
            logic [IDX_W-1:0] scrub_idx_c;

            always_comb begin : scrub_pick_comb
                logic             p_found_v, sp_found_v, ev_found_v;
                logic [WAY_W-1:0] p_way_v, sp_way_v, ev_way_v;
                logic [IDX_W-1:0] sp_idx_v, ev_idx_v;
                p_found_v   = 1'b0;
                p_way_v     = {WAY_W{1'b0}};
                sp_found_v  = 1'b0;
                sp_way_v    = {WAY_W{1'b0}};
                sp_idx_v    = {IDX_W{1'b0}};
                ev_found_v  = 1'b0;
                ev_way_v    = {WAY_W{1'b0}};
                ev_idx_v    = {IDX_W{1'b0}};
                for (int unsigned w = 0; w < WAYS; w++) begin
                    if (!p_found_v && probe_inv_c[w]) begin
                        p_found_v = 1'b1;
                        p_way_v   = w[WAY_W-1:0];
                    end
                    sp_idx_v = (WAYS == 1) ? IDX_W'(last_spec_set_q) : {last_spec_set_q, w[WAY_W-1:0]};
                    if (!sp_found_v && spec_squash_i && valid_q[sp_idx_v] && spec_q[sp_idx_v]) begin
                        sp_found_v = 1'b1;
                        sp_way_v   = w[WAY_W-1:0];
                    end
                    ev_idx_v = (WAYS == 1) ? IDX_W'(l1_evict_set_c) : {l1_evict_set_c, w[WAY_W-1:0]};
                    if (!ev_found_v && inv_l1_evict_i && valid_q[ev_idx_v]) begin
                        ev_found_v = 1'b1;
                        ev_way_v   = w[WAY_W-1:0];
                    end
                end

                scrub_any_c = 1'b0;
                scrub_idx_c = {IDX_W{1'b0}};
                if (scrub_pend_q[scrub_ptr_q] && !valid_q[scrub_ptr_q]) begin
                    scrub_any_c = 1'b1;
                    scrub_idx_c = scrub_ptr_q;
                end else if (sp_found_v) begin
                    scrub_any_c = 1'b1;
                    scrub_idx_c = (WAYS == 1) ? IDX_W'(last_spec_set_q) : {last_spec_set_q, sp_way_v};
                end else if (ev_found_v) begin
                    scrub_any_c = 1'b1;
                    scrub_idx_c = (WAYS == 1) ? IDX_W'(l1_evict_set_c) : {l1_evict_set_c, ev_way_v};
                end else if (p_found_v) begin
                    scrub_any_c = 1'b1;
                    scrub_idx_c = (WAYS == 1) ? IDX_W'(inv_probe_set_c) : {inv_probe_set_c, p_way_v};
                end
                scrub_fire_c = !MUT_NO_SCRUB && scrub_any_c && !upd_fire_c && !fill_valid_i;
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

            // -----------------------------------------------------------------
            // Dedicated Unreset Bulk 1D Per-Sector Data SRAM Write Block (NO if (rst_i)!)
            // -----------------------------------------------------------------
            always_ff @(posedge clk_i) begin : data_sram_unreset_ff
                if (sram_wr_en_c) begin
                    for (int unsigned b = 0; b < 16; b++) begin
                        if (sram_wbe_c[b])      data_sec0_q[sram_wr_addr_c][b * 8 +: 8] <= sram_wdata_c[b * 8 +: 8];
                        if (sram_wbe_c[16 + b]) data_sec1_q[sram_wr_addr_c][b * 8 +: 8] <= sram_wdata_c[(16 + b) * 8 +: 8];
                        if (sram_wbe_c[32 + b]) data_sec2_q[sram_wr_addr_c][b * 8 +: 8] <= sram_wdata_c[(32 + b) * 8 +: 8];
                        if (sram_wbe_c[48 + b]) data_sec3_q[sram_wr_addr_c][b * 8 +: 8] <= sram_wdata_c[(48 + b) * 8 +: 8];
                    end
                end
            end

            // -----------------------------------------------------------------
            // Compact Resettable Control & Counter State
            // -----------------------------------------------------------------
            always_ff @(posedge clk_i) begin : seq_state
                if (rst_i) begin
                    valid_q             <= {LINES{1'b0}};
                    spec_q              <= {LINES{1'b0}};
                    scrub_pend_q        <= {LINES{1'b0}};
                    sram_clean_q        <= {LINES{1'b0}};
                    plru_q              <= {SETS{1'b0}};
                    active_ctx_q        <= {CTX_W{1'b0}};
                    active_ctx_v_q      <= 1'b0;
                    scrub_ptr_q         <= {IDX_W{1'b0}};
                    last_spec_set_q     <= {SET_W{1'b0}};
                    for (int unsigned s = 0; s < SETS; s++) begin
                        rr_q[s] <= {WAY_W{1'b0}};
                    end
                    for (int unsigned idx = 0; idx < LINES; idx++) begin
                        sector_valid_q[idx] <= 4'b0000;
                    end
                    hit_ctr_q           <= 32'd0;
                    miss_ctr_q          <= 32'd0;
                    fill_ctr_q          <= 32'd0;
                    fill_refused_ctr_q  <= 32'd0;
                    inv_ctr_q           <= 32'd0;
                    race_refuse_ctr_q   <= 32'd0;
                    scrub_ctr_q         <= 32'd0;
                    evict_refused_ctr_q <= 32'd0;
                end else begin
                    for (int unsigned idx = 0; idx < LINES; idx++) begin
                        if (inv_entry_mask_c[idx]) begin
                            valid_q[idx]        <= 1'b0;
                            sector_valid_q[idx] <= 4'b0000;
                            spec_q[idx]         <= 1'b0;
                            if (!MUT_NO_SCRUB) begin
                                scrub_pend_q[idx] <= 1'b1;
                            end
                        end
                    end

                    if (scrub_fire_c) begin
                        scrub_pend_q[scrub_idx_c] <= 1'b0;
                        sram_clean_q[scrub_idx_c] <= 1'b1;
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

                    scrub_ptr_q <= scrub_ptr_q + IDX_W'(1);
                    if (fill_valid_i && fill_spec_i) begin
                        last_spec_set_q <= fill_set_c;
                    end

                    if (ctx_flash_inv_c || fill_ok_c) begin
                        active_ctx_q   <= fill_ctx_c;
                        active_ctx_v_q <= 1'b1;
                    end

                    if (fill_ok_c) begin
                        valid_q[fill_target_idx_c]      <= 1'b1;
                        spec_q[fill_target_idx_c]       <= fill_spec_i;
                        scrub_pend_q[fill_target_idx_c] <= 1'b0;
                        sram_clean_q[fill_target_idx_c] <= 1'b0;
                        plru_q[fill_set_c]              <= ~fill_way_c[0];
                        if (WAYS > 2) begin
                            rr_q[fill_set_c] <= (fill_way_c == WAY_W'(WAYS - 1)) ? {WAY_W{1'b0}} : (fill_way_c + WAY_W'(1));
                        end

                        if (|fill_merge_c) begin
                            sector_valid_q[fill_target_idx_c] <= sector_valid_q[fill_target_idx_c] | fill_sector_mask_i;
                        end else begin
                            sector_valid_q[fill_target_idx_c] <= fill_sector_mask_i;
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
                    if (scrub_fire_c ||
                        (!MUT_NO_SCRUB && fill_ok_c && !(|fill_merge_c) && (fill_sector_mask_i != 4'b1111))) begin
                        scrub_ctr_q <= scrub_ctr_q + 32'd1;
                    end
                end
            end

            logic [IDX_W-1:0] dbg_idx_c;
            assign dbg_idx_c           = (WAYS == 1) ? IDX_W'(dbg_set_full_c) : {dbg_set_full_c, dbg_way_full_c};
            assign dbg_valid_o         = valid_q[dbg_idx_c];
            assign dbg_pa_line_o       = dbg_pa_row_w[dbg_way_full_c * PA_W +: PA_W];
            assign dbg_sector_valid_o  = sector_valid_q[dbg_idx_c];
            assign dbg_line_inst_gen_o = dbg_igen_row_w[dbg_way_full_c * 16 +: 16];
            assign dbg_line_ver_o      = dbg_ver_row_w[dbg_way_full_c * 16  +: 16];
`ifdef SYNTHESIS
            assign dbg_data_w0_o       = 64'd0;
`else
            assign dbg_data_w0_o       = data_sec0_q[dbg_idx_c][63:0];
`endif
            assign dbg_spec_o          = spec_q[dbg_idx_c];
            assign dbg_scrub_pend_o    = scrub_pend_q[dbg_idx_c];

            assign hit_ctr_o           = hit_ctr_q;
            assign miss_ctr_o          = miss_ctr_q;
            assign fill_ctr_o          = fill_ctr_q;
            assign fill_refused_ctr_o  = fill_refused_ctr_q;
            assign inv_ctr_o           = inv_ctr_q;
            assign race_refuse_ctr_o   = race_refuse_ctr_q;
            assign scrub_ctr_o         = scrub_ctr_q;
            assign evict_refused_ctr_o = evict_refused_ctr_q;

`ifdef FORMAL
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
                        assert(f_sym_pa_row_w[57:6] != f_sym_pa_row_w[PA_W + 6 +: 52]);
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
                wire [4:0]       f_idx_w  = {f_sym_set, f_w[0]};
                wire [57:0]      f_pa_w   = f_sym_pa_row_w[f_w * PA_W    +: PA_W];
                wire [15:0]      f_ig_w   = f_sym_igen_row_w[f_w * 16    +: 16];
                wire [15:0]      f_vr_w   = f_sym_ver_row_w[f_w * 16     +: 16];
                wire [15:0]      f_pm_w   = active_ctx_q[CTX_PERM_LO     +: 16];
                wire [15:0]      f_as_w   = active_ctx_q[CTX_ASID_LO     +: 16];
                wire [15:0]      f_ow_w   = active_ctx_q[CTX_OWN_LO      +: 16];
                wire [1:0]       f_ht_w   = active_ctx_q[CTX_HART_LO     +: 2];
                wire [1:0]       f_pr_w   = active_ctx_q[CTX_PRIV_LO     +: 2];
                wire             f_vi_w   = active_ctx_q[CTX_VIRT_BIT];
                wire [13:0]      f_vm_w   = active_ctx_q[CTX_VMID_LO     +: 14];
                wire [511:0]     f_line_w = {data_sec3_q[f_idx_w], data_sec2_q[f_idx_w],
                                             data_sec1_q[f_idx_w], data_sec0_q[f_idx_w]};
                wire [127:0]     f_sec_w  = (f_sym_sec == 2'd0) ? data_sec0_q[f_idx_w] :
                                            (f_sym_sec == 2'd1) ? data_sec1_q[f_idx_w] :
                                            (f_sym_sec == 2'd2) ? data_sec2_q[f_idx_w] :
                                                                  data_sec3_q[f_idx_w];

                always @(posedge clk_i) begin : formal_way_props
                    if (f_past_valid_q && !rst_i && page_mode_i) begin
                        // 1. Clean-scrubbed data SRAM entries hold strictly zero payload & invalid metadata
                        if (sram_clean_q[f_idx_w]) begin
                            assert(!valid_q[f_idx_w]);
                            assert(!scrub_pend_q[f_idx_w]);
                            assert(sector_valid_q[f_idx_w] == 4'd0);
                            assert(spec_q[f_idx_w]         == 1'b0);
                            assert(f_sec_w                 == 128'd0);
                        end
                        if (!valid_q[f_idx_w]) begin
                            assert(sector_valid_q[f_idx_w] == 4'd0);
                            assert(!spec_q[f_idx_w]);
                        end else begin
                            assert(active_ctx_v_q);
                            assert(!scrub_pend_q[f_idx_w]);
                            assert(!sram_clean_q[f_idx_w]);
                        end
                        if (valid_q[f_idx_w] && !sector_valid_q[f_idx_w][f_sym_sec]) begin
                            assert(f_sec_w == 128'd0);
                        end
                        if (valid_q[f_idx_w]) begin
                            assert(f_pa_w[9:6] == f_sym_set);
                        end
                        if (req_hit_o && (req_set_c == f_sym_set) && (req_hit_way_o == f_w[0])) begin
                            assert(valid_q[f_idx_w]);
                            assert(active_ctx_v_q);
                            assert(f_pa_w == req_pa_line_c);
                            assert(f_ht_w == req_hart_id_i);
                            assert(f_pr_w == req_priv_i);
                            assert(f_vi_w == req_virt_i);
                            assert(f_vm_w == req_vmid_i);
                            assert(f_as_w == req_asid_i);
                            assert(f_pm_w == req_perm_gen_i);
                            assert(f_ow_w == req_owner_gen_i);
                            assert(f_ig_w == req_line_inst_gen_i);
                            assert(f_vr_w == req_line_ver_i);
                        end
                        if (req2_hit_o && (req2_set_c == f_sym_set) && (req2_hit_way_o == f_w[0])) begin
                            assert(valid_q[f_idx_w]);
                            assert(active_ctx_v_q);
                            assert(f_pa_w == req2_pa_line_c);
                            assert(f_ht_w == req2_hart_id_i);
                            assert(f_pr_w == req2_priv_i);
                            assert(f_vi_w == req2_virt_i);
                            assert(f_vm_w == req2_vmid_i);
                            assert(f_as_w == req2_asid_i);
                            assert(f_pm_w == req2_perm_gen_i);
                            assert(f_ow_w == req2_owner_gen_i);
                            assert(f_ig_w == req2_line_inst_gen_i);
                            assert(f_vr_w == req2_line_ver_i);
                        end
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
                            assert(f_sec_w                 == $past(f_sec_w));
                        end
                        if (!$past(rst_i) &&
                            ($past(req_valid_i && req_pin_i && req_hit_o) &&
                             ($past(req_set_c) == f_sym_set) &&
                             ($past(req_hit_way_o) == f_w[0]))) begin
                            assert(valid_q[f_idx_w]);
                            assert(f_pa_w == $past(f_pa_w));
                            assert(f_as_w == $past(f_as_w));
                            assert(f_pr_w == $past(f_pr_w));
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
                            assert(scrub_pend_q[f_idx_w] || sram_clean_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(upd_entry_mask_c[f_idx_w]) &&
                            !$past(inv_entry_mask_c[f_idx_w]) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(valid_q[f_idx_w]);
                            if ($past(upd_store_wstrb_i[f_sym_byte])) begin
                                assert(f_line_w[($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                       $past(upd_store_wdata_i[f_sym_byte*8 +: 8]));
                            end else begin
                                assert(f_line_w[($past(upd_word_c) * 64) + (f_sym_byte * 8) +: 8] ==
                                       $past(f_line_w[(upd_word_c * 64) + (f_sym_byte * 8) +: 8]));
                            end
                        end
                        if (!$past(rst_i) &&
                            $past(valid_q[f_idx_w]) &&
                            $past(inv_snoop_i) &&
                            ($past(f_pa_w) == $past(snoop_line_c)) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(!valid_q[f_idx_w]);
                        end
                        if (!$past(rst_i) &&
                            $past(valid_q[f_idx_w]) &&
                            $past(upd_store_i) && !$past(st_upd_en_i) &&
                            ($past(f_pa_w) == $past(upd_line_c)) &&
                            !($past(fill_installed_o) && ($past(fill_target_idx_c) == f_idx_w))) begin
                            assert(!valid_q[f_idx_w]);
                        end
                    end
                end
            end
`endif

`ifdef MOSAIC_TILE_L0_OPT_PORTS
            assign sram_active_slices_o  = {((NUM_BANKS >= 4) ? 16 : 8){1'b0}};
            assign l0_hit_suppress_l1d_o = {req2_hit_o, req_hit_o};
            assign bank_1rw_conflict_o   = {((NUM_BANKS >= 4) ? 4 : 2){1'b0}};
`endif
        end else begin : g_banked
            // =================================================================
            // Generate Mode 1: Wave 11B + 14A-1 Multi-Bank Unreset 1R1W SRAM
            // Tile-L0 (2-bank or 4-bank XOR-hashed + optional Hard-DTCM)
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
            logic [3:0]  b_lk_extra_sec [NB];

            logic        b_lk_hit       [NB];
            /* verilator lint_off UNUSEDSIGNAL */
            logic        b_lk_fallback  [NB];
            logic [3:0]  b_sram_active_slices  [NB];
            logic        b_l0_hit_suppress_l1d [NB];
            logic        b_lk_1rw_conflict     [NB];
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
                        b_lk_extra_sec[b] = (req2_valid_i && !p1_own_bank_c && p0_p1_same_dom_c && !p1_cross_64b_c)
                                            ? p1_sec_mask_c : 4'b0000;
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
                        b_lk_extra_sec[b] = 4'b0000;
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
                        b_lk_extra_sec[b] = 4'b0000;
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

            logic [127:0]      b_mbist_dout [0:NB-1];
            logic              mbist_bank_q;

            genvar gb;
            for (gb = 0; gb < NB; gb = gb + 1) begin : g_b
                wire [3:0] b_mbist_en_c = (mbist_en_i && ({31'd0, mbist_sel_i[2]} == gb))
                                        ? (4'b0001 << mbist_sel_i[1:0])
                                        : 4'b0000;

                mosaic_tile_l0_bank #(
                    .BANK_W             (BANK_W),
                    .BANK_ID            (gb),
                    .BANK_SETS          (BANK_SETS),
                    .WAYS               (WAYS),
                    .LINES_PER_PAGE     (LINES_PER_PAGE),
                    .SYNC_DATA_RD       (SYNC_DATA_RD),
                    .ENABLE_DTCM_MODE   (ENABLE_DTCM_MODE),
                    .DTCM_WAYS          (DTCM_WAYS),
                    .DTCM_BASE_PA       (DTCM_BASE_PA),
                    .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM)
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
                    .lk_extra_sec_mask_i  (b_lk_extra_sec[gb]),
                    .lk_hit_o             (b_lk_hit[gb]),
                    .lk_fallback_o        (b_lk_fallback[gb]),
                    .lk_raw_hit_o         (b_lk_raw_hit[gb]),
                    .lk_inv_blocked_o     (b_lk_inv_blk[gb]),
                    .lk_hit_way_o         (b_lk_hit_way[gb]),
                    .lk_hit_sec_valid_o   (b_lk_hit_sec[gb]),
                    .lk_data_o            (b_lk_data[gb]),
                    .lk_rline_q_o         (b_lk_rline_q[gb]),
                    .sram_active_slices_o (b_sram_active_slices[gb]),
                    .l0_hit_suppress_l1d_o(b_l0_hit_suppress_l1d[gb]),
                    .lk_1rw_conflict_o    (b_lk_1rw_conflict[gb]),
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
                    .ev_evict_refused_o   (b_ev_evref[gb]),
                    .mbist_en_i           (b_mbist_en_c),
                    .mbist_we_i           (mbist_we_i),
                    .mbist_addr_i         (mbist_addr_i),
                    .mbist_din_i          (mbist_din_i),
                    .mbist_dout_o         (b_mbist_dout[gb])
                );
            end

            always_ff @(posedge clk_i) begin : ff_l0_mbist_bank
                if (rst_i)           mbist_bank_q <= 1'b0;
                else if (mbist_en_i) mbist_bank_q <= mbist_sel_i[2];
            end
            assign mbist_dout_o = mbist_bank_q ? b_mbist_dout[(NB > 1) ? 1 : 0] : b_mbist_dout[0];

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
            // Replicated per-bank offset/bank FFs eliminate high-fanout FF pins on 4-bank 64B lines.
            logic              r0_valid_q;
            logic [BANK_W-1:0] r0_bank_q;
            logic [5:0]        r0_off_b_q  [0:NB-1];
            logic [1:0]        r0_size_q;
            logic              r1_valid_q;
            logic [BANK_W-1:0] r1_bank_q;
            logic [5:0]        r1_off_b_q  [0:NB-1];
            logic [1:0]        r1_size_q;

            logic [31:0] hit_ctr_q, miss_ctr_q, fill_ctr_q, fill_refused_ctr_q;
            logic [31:0] inv_ctr_q, race_refuse_ctr_q, scrub_ctr_q, evict_refused_ctr_q;
            (* keep *) logic [27:0] hit_hi_p1_w, miss_hi_p1_w, race_hi_p1_w, fill_hi_p1_w;
            (* keep *) logic [27:0] fref_hi_p1_w, inv_hi_p1_w, scrub_hi_p1_w, evref_hi_p1_w;
            assign hit_hi_p1_w   = hit_ctr_q[31:4]           + 28'd1;
            assign miss_hi_p1_w  = miss_ctr_q[31:4]          + 28'd1;
            assign race_hi_p1_w  = race_refuse_ctr_q[31:4]   + 28'd1;
            assign fill_hi_p1_w  = fill_ctr_q[31:4]          + 28'd1;
            assign fref_hi_p1_w  = fill_refused_ctr_q[31:4]  + 28'd1;
            assign inv_hi_p1_w   = inv_ctr_q[31:4]           + 28'd1;
            assign scrub_hi_p1_w = scrub_ctr_q[31:4]         + 28'd1;
            assign evref_hi_p1_w = evict_refused_ctr_q[31:4] + 28'd1;

            logic        f1_bank_conflict_c;
            assign f1_bank_conflict_c = fill_valid_i && fill2_valid_i && (f0_bank_c == f1_bank_c);

            // Carry-select 4b/28b perf-counter increment: high 28b +1 is precomputed on
            // (* keep *) wires in parallel with late 3-bit increment so 32b counters
            // never sit on the banked R2R critical path (zero latency change).
            function automatic logic [31:0] ctr_add_fast(
                input logic [31:0] cur_v,
                input logic [27:0] hi_p1_v,
                input logic [2:0]  inc_v
            );
                logic [4:0] lo_s;
                lo_s = {1'b0, cur_v[3:0]} + {2'b00, inc_v};
                ctr_add_fast = {lo_s[4] ? hi_p1_v : cur_v[31:4], lo_s[3:0]};
            endfunction

            always_ff @(posedge clk_i) begin : banked_pipe_ctr_ff
                if (rst_i) begin
                    r0_valid_q          <= 1'b0;
                    r0_bank_q           <= {BANK_W{1'b0}};
                    r0_size_q           <= 2'd0;
                    r1_valid_q          <= 1'b0;
                    r1_bank_q           <= {BANK_W{1'b0}};
                    r1_size_q           <= 2'd0;
                    for (int b = 0; b < NB; b++) begin
                        r0_off_b_q[b]   <= 6'd0;
                        r1_off_b_q[b]   <= 6'd0;
                    end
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
                    r0_size_q  <= req_size_i;

                    r1_valid_q <= req2_hit_o;
                    r1_bank_q  <= p1_bank_c;
                    r1_size_q  <= req2_size_i;
                    for (int b = 0; b < NB; b++) begin
                        r0_off_b_q[b] <= req_pa_i[5:0];
                        r1_off_b_q[b] <= req2_pa_i[5:0];
                    end

                    begin
                        logic [1:0] hit_inc_v, miss_inc_v, race_inc_v;
                        logic [2:0] fill_inc_v, fref_inc_v, scrub_inc_v, evref_inc_v;
                        logic       p0_race_v, p1_race_v, inv_any_v;
                        p0_race_v   = req_valid_i && !req_hit_o && b_lk_raw_hit[p0_bank_c] && b_lk_inv_blk[p0_bank_c];
                        p1_race_v   = p1_own_bank_c && !req2_hit_o && b_lk_raw_hit[p1_bank_c] && b_lk_inv_blk[p1_bank_c];
                        hit_inc_v   = {1'b0, req_hit_o} + {1'b0, req2_hit_o};
                        miss_inc_v  = {1'b0, (req_valid_i && !req_hit_o)} +
                                      {1'b0, (req2_valid_i && !req2_hit_o)};
                        race_inc_v  = {1'b0, p0_race_v} + {1'b0, p1_race_v};
                        fill_inc_v  = 3'd0;
                        fref_inc_v  = {2'b00, f1_bank_conflict_c};
                        inv_any_v   = 1'b0;
                        scrub_inc_v = 3'd0;
                        evref_inc_v = 3'd0;
                        for (int b = 0; b < NB; b++) begin
                            fill_inc_v  = fill_inc_v  + {2'b00, b_ev_fill[b]};
                            fref_inc_v  = fref_inc_v  + {2'b00, b_ev_fref[b]};
                            inv_any_v   = inv_any_v   | b_ev_inv[b];
                            scrub_inc_v = scrub_inc_v + {2'b00, b_ev_scrub[b]};
                            evref_inc_v = evref_inc_v + {2'b00, b_ev_evref[b]};
                        end

                        hit_ctr_q           <= ctr_add_fast(hit_ctr_q,           hit_hi_p1_w,   {1'b0, hit_inc_v});
                        miss_ctr_q          <= ctr_add_fast(miss_ctr_q,          miss_hi_p1_w,  {1'b0, miss_inc_v});
                        race_refuse_ctr_q   <= ctr_add_fast(race_refuse_ctr_q,   race_hi_p1_w,  {1'b0, race_inc_v});
                        fill_ctr_q          <= ctr_add_fast(fill_ctr_q,          fill_hi_p1_w,  fill_inc_v);
                        fill_refused_ctr_q  <= ctr_add_fast(fill_refused_ctr_q,  fref_hi_p1_w,  fref_inc_v);
                        inv_ctr_q           <= ctr_add_fast(inv_ctr_q,           inv_hi_p1_w,   {2'b00, inv_any_v});
                        scrub_ctr_q         <= ctr_add_fast(scrub_ctr_q,         scrub_hi_p1_w, scrub_inc_v);
                        evict_refused_ctr_q <= ctr_add_fast(evict_refused_ctr_q, evref_hi_p1_w, evref_inc_v);
                    end
                end
            end

            // Extract unsigned 64-bit word from registered bank line read.
            // Pre-slice the 128b adjacent word pair per bank using per-bank replicated
            // offset FFs, then shift to 64b BEFORE the bank mux so bank-select fanout <= 64!
            always_comb begin : sync_extract_comb
                logic [63:0] sh0_b [0:NB-1];
                logic [63:0] sh1_b [0:NB-1];
                logic [63:0] sh0, sh1;

                for (int b = 0; b < NB; b++) begin
                    logic [2:0]   w0a, w0b, w1a, w1b;
                    logic [127:0] tw0, tw1;
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [127:0] s0_full, s1_full;
                    /* verilator lint_on UNUSEDSIGNAL */
                    w0a     = r0_off_b_q[b][5:3];
                    w0b     = (w0a == 3'd7) ? 3'd7 : (w0a + 3'd1);
                    tw0     = {b_lk_rline_q[b][w0b * 64 +: 64], b_lk_rline_q[b][w0a * 64 +: 64]};
                    s0_full = tw0 >> {r0_off_b_q[b][2:0], 3'b000};
                    sh0_b[b] = s0_full[63:0];

                    w1a     = r1_off_b_q[b][5:3];
                    w1b     = (w1a == 3'd7) ? 3'd7 : (w1a + 3'd1);
                    tw1     = {b_lk_rline_q[b][w1b * 64 +: 64], b_lk_rline_q[b][w1a * 64 +: 64]};
                    s1_full = tw1 >> {r1_off_b_q[b][2:0], 3'b000};
                    sh1_b[b] = s1_full[63:0];
                end
                sh0 = sh0_b[r0_bank_q];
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

                sh1 = sh1_b[r1_bank_q];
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

`ifdef MOSAIC_TILE_L0_OPT_PORTS
            for (gb = 0; gb < NB; gb = gb + 1) begin : g_telem_pack
                assign sram_active_slices_o[gb * 4 +: 4] = b_sram_active_slices[gb];
                assign bank_1rw_conflict_o[gb]           = b_lk_1rw_conflict[gb];
            end
            assign l0_hit_suppress_l1d_o = {
                p1_own_bank_c ? b_l0_hit_suppress_l1d[p1_bank_c] : p1_shared_hit_c,
                req_valid_i && b_l0_hit_suppress_l1d[p0_bank_c]
            };
`endif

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
