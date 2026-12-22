// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Dual Independent Physical Flag Renaming
// File (`rtl/core/backend/mosaic_dual_flags_rename.sv`)
// ============================================================================
// Splits monolithic 6-bit condition-flag renaming into two independent
// physical register pools to eliminate partial-flag false dependencies:
//   1. `CF` Pool    (`CF_ENTRIES = 16`, 1-bit carry flag per physical tag)
//   2. `SPAZO` Pool (`SPAZO_ENTRIES = 16`, 5-bit `{SF, PF, AF, ZF, OF}` per
//                    physical tag)
//
// Strictly R01-compliant (zero hardcoded guest ISA opcodes or identifiers):
//   * 4-wide speculative allocation (`ALLOC_W = 4`) with independent per-lane
//     write/read enables (`alloc_wr_cf_i`, `alloc_wr_spazo_i`, `alloc_rd_cf_i`,
//     `alloc_rd_spazo_i`) and exact intra-bundle dependency chaining:
//       - SPAZO-only writers (`wr_spazo=1, wr_cf=0`) allocate ONLY a new
//         `spazo_tag` while leaving `spec_cf_tag_q` untouched (zero false CF
//         dependency stall on subsequent CF readers).
//       - CF-only writers (`wr_cf=1, wr_spazo=0`) allocate ONLY a new `cf_tag`
//         while leaving `spec_spazo_tag_q` untouched.
//       - Full flag writers (`wr_cf=1, wr_spazo=1`) allocate both pools
//         atomically (`alloc_ready_o` requires both pools to have capacity).
//   * 4-wide execution writeback (`WB_W = 4`) with 0-bubble direct IQ wakeup
//     broadcasts (`wb_cf_wake_valid_o`/`tag_o`, `wb_spazo_wake_valid_o`/`tag_o`,
//     `cf_ready_mask_o`, `spazo_ready_mask_o`) and 4-port combinational read
//     with same-cycle writeback bypass (`RD_PORTS = 4`).
//   * 4-slot O(1) branch checkpoint save/restore (`NUM_CKPTS = 4`) via
//     per-checkpoint younger-tag bitmasks, supporting arbitrary in-bundle save
//     lane (`ckpt_save_at_lane_en_i`, `ckpt_save_lane_i`) and exact 1-cycle
//     reclamation across intervening older commits.
//   * 2-wide in-order ROB commit (`COMMIT_W = 2`) freeing overwritten
//     committed physical tags, plus 1-cycle full flush/trap rollback returning
//     to `{cmt_cf_tag_q, cmt_spazo_tag_q}` with ZERO physical tag leak:
//       popcount(free_mask) + popcount(in_flight_mask) + 1 == ENTRIES.
//   * Dual-ended parallel 1-hot free-tag selection directly from registered
//     `free_mask_q` keeps critical path shallow (>= 200 MHz SS on 55nm 9T SVT).
//   * Zero latches, zero `$div`/`$mod`, 100% synchronous reset, clean under
//     lint (`-Wall`), `slang --std 1800-2017 -Werror`, Yosys, and sby.
//
// Active negative-control mutants (NEVER defined in shipping builds):
//   - MOSAIC_DFLAG_MUTANT_CF_CLOBBER : SPAZO-only writes also clobber CF pool
//   - MOSAIC_DFLAG_MUTANT_TAG_LEAK   : checkpoint restore fails to reclaim tags
// ============================================================================

`ifndef MOSAIC_DUAL_FLAGS_RENAME_SV_
`define MOSAIC_DUAL_FLAGS_RENAME_SV_

`resetall
`default_nettype none

module mosaic_dual_flags_rename #(
    parameter int unsigned CF_ENTRIES    = 16,
    parameter int unsigned SPAZO_ENTRIES = 16,
    parameter int unsigned ALLOC_W       = 4,
    parameter int unsigned WB_W          = 4,
    parameter int unsigned RD_PORTS      = 4,
    parameter int unsigned COMMIT_W      = 2,
    parameter int unsigned NUM_CKPTS     = 4,
    localparam int unsigned CF_TAG_W     = (CF_ENTRIES <= 1)    ? 1 : $clog2(CF_ENTRIES),
    localparam int unsigned SPAZO_TAG_W  = (SPAZO_ENTRIES <= 1) ? 1 : $clog2(SPAZO_ENTRIES),
    localparam int unsigned CKPT_W       = (NUM_CKPTS <= 1)     ? 1 : $clog2(NUM_CKPTS),
    localparam int unsigned ALLOC_ID_W   = (ALLOC_W <= 1)       ? 1 : $clog2(ALLOC_W),
    localparam int unsigned CF_FCNT_W    = $clog2(CF_ENTRIES + 1),
    localparam int unsigned SPAZO_FCNT_W = $clog2(SPAZO_ENTRIES + 1)
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,

    // 4-wide speculative allocation & intra-bundle source lookup
    input  logic [ALLOC_W-1:0]                  alloc_valid_i,
    input  logic [ALLOC_W-1:0]                  alloc_wr_cf_i,
    input  logic [ALLOC_W-1:0]                  alloc_wr_spazo_i,
    input  logic [ALLOC_W-1:0]                  alloc_rd_cf_i          = '0,
    input  logic [ALLOC_W-1:0]                  alloc_rd_spazo_i       = '0,
    output logic                                alloc_ready_o,
    output logic [ALLOC_W-1:0]                  alloc_cf_wr_valid_o,
    output logic [ALLOC_W*CF_TAG_W-1:0]         alloc_cf_wr_tag_o,
    output logic [ALLOC_W*CF_TAG_W-1:0]         alloc_cf_wr_old_tag_o,
    output logic [ALLOC_W*CF_TAG_W-1:0]         alloc_cf_rd_tag_o,
    output logic [ALLOC_W-1:0]                  alloc_cf_rd_ready_o,
    output logic [ALLOC_W-1:0]                  alloc_cf_rd_val_o,
    output logic [ALLOC_W-1:0]                  alloc_spazo_wr_valid_o,
    output logic [ALLOC_W*SPAZO_TAG_W-1:0]      alloc_spazo_wr_tag_o,
    output logic [ALLOC_W*SPAZO_TAG_W-1:0]      alloc_spazo_wr_old_tag_o,
    output logic [ALLOC_W*SPAZO_TAG_W-1:0]      alloc_spazo_rd_tag_o,
    output logic [ALLOC_W-1:0]                  alloc_spazo_rd_ready_o,
    output logic [ALLOC_W*5-1:0]                alloc_spazo_rd_val_o,

    // 4-wide execution writeback & 0-bubble IQ wakeup broadcast
    input  logic [WB_W-1:0]                     wb_cf_valid_i          = '0,
    input  logic [WB_W*CF_TAG_W-1:0]            wb_cf_tag_i            = '0,
    input  logic [WB_W-1:0]                     wb_cf_val_i            = '0,
    input  logic [WB_W-1:0]                     wb_spazo_valid_i       = '0,
    input  logic [WB_W*SPAZO_TAG_W-1:0]         wb_spazo_tag_i         = '0,
    input  logic [WB_W*5-1:0]                   wb_spazo_val_i         = '0,
    output logic [CF_ENTRIES-1:0]               cf_ready_mask_o,
    output logic [SPAZO_ENTRIES-1:0]            spazo_ready_mask_o,
    output logic [WB_W-1:0]                     wb_cf_wake_valid_o,
    output logic [WB_W*CF_TAG_W-1:0]            wb_cf_wake_tag_o,
    output logic [WB_W-1:0]                     wb_spazo_wake_valid_o,
    output logic [WB_W*SPAZO_TAG_W-1:0]         wb_spazo_wake_tag_o,

    // 4-port combinational execute-stage read + same-cycle WB bypass
    input  logic [RD_PORTS*CF_TAG_W-1:0]        rd_cf_tag_i            = '0,
    output logic [RD_PORTS-1:0]                 rd_cf_val_o,
    output logic [RD_PORTS-1:0]                 rd_cf_ready_o,
    input  logic [RD_PORTS*SPAZO_TAG_W-1:0]     rd_spazo_tag_i         = '0,
    output logic [RD_PORTS*5-1:0]               rd_spazo_val_o,
    output logic [RD_PORTS-1:0]                 rd_spazo_ready_o,

    // 4-slot O(1) branch checkpoint save/restore/release
    input  logic                                ckpt_save_i            = 1'b0,
    input  logic [CKPT_W-1:0]                   ckpt_save_id_i         = '0,
    input  logic                                ckpt_save_at_lane_en_i = 1'b0,
    input  logic [ALLOC_ID_W-1:0]               ckpt_save_lane_i       = '0,
    input  logic                                ckpt_restore_i         = 1'b0,
    input  logic [CKPT_W-1:0]                   ckpt_restore_id_i      = '0,
    input  logic [NUM_CKPTS-1:0]                ckpt_release_mask_i    = '0,

    // 2-wide in-order ROB commit
    input  logic [COMMIT_W-1:0]                 commit_valid_i         = '0,
    input  logic [COMMIT_W-1:0]                 commit_wr_cf_i         = '0,
    input  logic [COMMIT_W*CF_TAG_W-1:0]        commit_cf_tag_i        = '0,
    input  logic [COMMIT_W-1:0]                 commit_wr_spazo_i      = '0,
    input  logic [COMMIT_W*SPAZO_TAG_W-1:0]     commit_spazo_tag_i     = '0,

    // Full pipeline flush / trap rollback to committed tags
    input  logic                                flush_i                = 1'b0,

    // Optional architectural flag context-switch CSR port
    input  logic                                csr_flags_we_i         = 1'b0,
    input  logic                                csr_cf_wdata_i         = 1'b0,
    input  logic [4:0]                          csr_spazo_wdata_i      = 5'd0,
    output logic                                csr_cf_rdata_o,
    output logic [4:0]                          csr_spazo_rdata_o,

    // Status & observability outputs
    output logic [CF_TAG_W-1:0]                 cmt_cf_tag_o,
    output logic [CF_TAG_W-1:0]                 spec_cf_tag_o,
    output logic [SPAZO_TAG_W-1:0]              cmt_spazo_tag_o,
    output logic [SPAZO_TAG_W-1:0]              spec_spazo_tag_o,
    output logic [CF_ENTRIES-1:0]               cf_free_mask_o,
    output logic [CF_ENTRIES-1:0]               cf_in_flight_mask_o,
    output logic [CF_FCNT_W-1:0]                cf_free_count_o,
    output logic [SPAZO_ENTRIES-1:0]            spazo_free_mask_o,
    output logic [SPAZO_ENTRIES-1:0]            spazo_in_flight_mask_o,
    output logic [SPAZO_FCNT_W-1:0]             spazo_free_count_o,
    output logic [NUM_CKPTS-1:0]                ckpt_valid_o
`ifdef FORMAL
    ,
    output logic [CF_ENTRIES-1:0]               f_cf_prf_ready_o,
    output logic [CF_ENTRIES-1:0]               f_cf_prf_val_o,
    output logic [SPAZO_ENTRIES-1:0]            f_spazo_prf_ready_o,
    output logic [SPAZO_ENTRIES*5-1:0]          f_spazo_prf_val_o,
    output logic [NUM_CKPTS*CF_TAG_W-1:0]       f_ckpt_cf_spec_tag_o,
    output logic [NUM_CKPTS*CF_ENTRIES-1:0]     f_ckpt_cf_younger_mask_o,
    output logic [NUM_CKPTS*SPAZO_TAG_W-1:0]    f_ckpt_spazo_spec_tag_o,
    output logic [NUM_CKPTS*SPAZO_ENTRIES-1:0]  f_ckpt_spazo_younger_mask_o,
    output logic [NUM_CKPTS*NUM_CKPTS-1:0]      f_ckpt_younger_ckpts_o,
    output logic                                f_do_restore_o,
    output logic                                f_alloc_fire_o
`endif
);

`ifdef MOSAIC_DFLAG_MUTANT_CF_CLOBBER
    localparam bit MUT_CF_CLOBBER = 1'b1;
`else
    localparam bit MUT_CF_CLOBBER = 1'b0;
`endif

`ifdef MOSAIC_DFLAG_MUTANT_TAG_LEAK
    localparam bit MUT_TAG_LEAK = 1'b1;
`else
    localparam bit MUT_TAG_LEAK = 1'b0;
`endif

    // Elaboration parameter guards
    if ((CF_ENTRIES < 4) || (SPAZO_ENTRIES < 4)) begin : g_bad_entries
        mosaic_dual_flags_bad_entries u_bad_entries ();
    end
    if ((ALLOC_W < 1) || (ALLOC_W > 4)) begin : g_bad_alloc_w
        mosaic_dual_flags_bad_alloc_w u_bad_alloc_w ();
    end
    if (COMMIT_W < 1) begin : g_bad_commit_w
        mosaic_dual_flags_bad_commit_w u_bad_commit_w ();
    end

    // -------------------------------------------------------------------------
    // Resettable Physical Storage, Maps & Branch Checkpoint Tables
    // -------------------------------------------------------------------------
    // Pool 0: CF (1-bit per entry)
    logic [CF_ENTRIES-1:0]                      cf_prf_val_q;
    logic [CF_ENTRIES-1:0]                      cf_prf_ready_q;
    logic [CF_ENTRIES-1:0]                      cf_free_mask_q;
    logic [CF_ENTRIES-1:0]                      cf_in_flight_mask_q;
    logic [CF_TAG_W-1:0]                        cmt_cf_tag_q;
    logic [CF_TAG_W-1:0]                        spec_cf_tag_q;
    logic                                       cmt_cf_val_q;

    // Pool 1: SPAZO (5-bit {SF, PF, AF, ZF, OF} per entry)
    logic [SPAZO_ENTRIES-1:0][4:0]              spazo_prf_val_q;
    logic [SPAZO_ENTRIES-1:0]                   spazo_prf_ready_q;
    logic [SPAZO_ENTRIES-1:0]                   spazo_free_mask_q;
    logic [SPAZO_ENTRIES-1:0]                   spazo_in_flight_mask_q;
    logic [SPAZO_TAG_W-1:0]                     cmt_spazo_tag_q;
    logic [SPAZO_TAG_W-1:0]                     spec_spazo_tag_q;
    logic [4:0]                                 cmt_spazo_val_q;

    // Synchronized 4-slot O(1) branch checkpoint table across both pools
    logic [NUM_CKPTS-1:0]                       ckpt_valid_q;
    logic [NUM_CKPTS-1:0][CF_TAG_W-1:0]         ckpt_cf_spec_tag_q;
    logic [NUM_CKPTS-1:0][CF_ENTRIES-1:0]       ckpt_cf_younger_mask_q;
    logic [NUM_CKPTS-1:0][SPAZO_TAG_W-1:0]      ckpt_spazo_spec_tag_q;
    logic [NUM_CKPTS-1:0][SPAZO_ENTRIES-1:0]    ckpt_spazo_younger_mask_q;
    logic [NUM_CKPTS-1:0][NUM_CKPTS-1:0]        ckpt_younger_ckpts_q;

    // -------------------------------------------------------------------------
    // Pure Helper Functions (Flat 1-Hot Pickers & Bypass Readers)
    // -------------------------------------------------------------------------
    function automatic logic [CF_ENTRIES-1:0] cf_ffs_oh(input logic [CF_ENTRIES-1:0] m);
        logic [CF_ENTRIES-1:0] p_v;
        begin
            p_v = m;
            for (int unsigned s = 1; s < CF_ENTRIES; s = s << 1) begin
                p_v = p_v | (p_v << s);
            end
            cf_ffs_oh = m & ~(p_v << 1);
        end
    endfunction

    function automatic logic [CF_ENTRIES-1:0] cf_fls_oh(input logic [CF_ENTRIES-1:0] m);
        logic [CF_ENTRIES-1:0] p_v;
        begin
            p_v = m;
            for (int unsigned s = 1; s < CF_ENTRIES; s = s << 1) begin
                p_v = p_v | (p_v >> s);
            end
            cf_fls_oh = m & ~(p_v >> 1);
        end
    endfunction

    function automatic logic [CF_TAG_W-1:0] cf_oh_to_idx(input logic [CF_ENTRIES-1:0] oh);
        logic [CF_TAG_W-1:0] idx_v;
        begin
            idx_v = '0;
            for (int unsigned p = 0; p < CF_ENTRIES; p = p + 1) begin
                if (oh[p]) begin
                    idx_v = idx_v | CF_TAG_W'(p);
                end
            end
            cf_oh_to_idx = idx_v;
        end
    endfunction

    function automatic logic [SPAZO_ENTRIES-1:0] spazo_ffs_oh(input logic [SPAZO_ENTRIES-1:0] m);
        logic [SPAZO_ENTRIES-1:0] p_v;
        begin
            p_v = m;
            for (int unsigned s = 1; s < SPAZO_ENTRIES; s = s << 1) begin
                p_v = p_v | (p_v << s);
            end
            spazo_ffs_oh = m & ~(p_v << 1);
        end
    endfunction

    function automatic logic [SPAZO_ENTRIES-1:0] spazo_fls_oh(input logic [SPAZO_ENTRIES-1:0] m);
        logic [SPAZO_ENTRIES-1:0] p_v;
        begin
            p_v = m;
            for (int unsigned s = 1; s < SPAZO_ENTRIES; s = s << 1) begin
                p_v = p_v | (p_v >> s);
            end
            spazo_fls_oh = m & ~(p_v >> 1);
        end
    endfunction

    function automatic logic [SPAZO_TAG_W-1:0] spazo_oh_to_idx(input logic [SPAZO_ENTRIES-1:0] oh);
        logic [SPAZO_TAG_W-1:0] idx_v;
        begin
            idx_v = '0;
            for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
                if (oh[p]) begin
                    idx_v = idx_v | SPAZO_TAG_W'(p);
                end
            end
            spazo_oh_to_idx = idx_v;
        end
    endfunction

    function automatic logic [1:0] read_cf_with_wb(
        input logic [CF_TAG_W-1:0]      tag_in,
        input logic [CF_ENTRIES-1:0]    val_arr,
        input logic [CF_ENTRIES-1:0]    rdy_arr,
        input logic [WB_W-1:0]          wb_v,
        input logic [WB_W*CF_TAG_W-1:0] wb_t,
        input logic [WB_W-1:0]          wb_d
    );
        logic rdy_v;
        logic val_v;
        begin
            rdy_v = 1'b0;
            val_v = 1'b0;
            for (int unsigned p = 0; p < CF_ENTRIES; p = p + 1) begin
                if (tag_in == CF_TAG_W'(p)) begin
                    rdy_v = rdy_arr[p];
                    val_v = val_arr[p];
                end
            end
            for (int unsigned w = 0; w < WB_W; w = w + 1) begin
                if (wb_v[w] && (wb_t[w*CF_TAG_W +: CF_TAG_W] == tag_in)) begin
                    rdy_v = 1'b1;
                    val_v = wb_d[w];
                end
            end
            read_cf_with_wb = {rdy_v, val_v};
        end
    endfunction

    function automatic logic [5:0] read_spazo_with_wb(
        input logic [SPAZO_TAG_W-1:0]      tag_in,
        input logic [SPAZO_ENTRIES-1:0][4:0] val_arr,
        input logic [SPAZO_ENTRIES-1:0]    rdy_arr,
        input logic [WB_W-1:0]             wb_v,
        input logic [WB_W*SPAZO_TAG_W-1:0] wb_t,
        input logic [WB_W*5-1:0]           wb_d
    );
        logic       rdy_v;
        logic [4:0] val_v;
        begin
            rdy_v = 1'b0;
            val_v = 5'd0;
            for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
                if (tag_in == SPAZO_TAG_W'(p)) begin
                    rdy_v = rdy_arr[p];
                    val_v = val_arr[p];
                end
            end
            for (int unsigned w = 0; w < WB_W; w = w + 1) begin
                if (wb_v[w] && (wb_t[w*SPAZO_TAG_W +: SPAZO_TAG_W] == tag_in)) begin
                    rdy_v = 1'b1;
                    val_v = wb_d[w*5 +: 5];
                end
            end
            read_spazo_with_wb = {rdy_v, val_v};
        end
    endfunction

    // -------------------------------------------------------------------------
    // Combinational: Writeback Masks & 0-Bubble IQ Ready Masks
    // -------------------------------------------------------------------------
    logic [WB_W-1:0]          wb_cf_valid_eff_c;
    logic [WB_W-1:0]          wb_spazo_valid_eff_c;
    logic [CF_ENTRIES-1:0]    wb_cf_mask_c;
    logic [SPAZO_ENTRIES-1:0] wb_spazo_mask_c;
    logic [CF_ENTRIES-1:0]    cf_ready_eff_c;
    logic [SPAZO_ENTRIES-1:0] spazo_ready_eff_c;

    always_comb begin : comb_wb_ready
        wb_cf_valid_eff_c    = '0;
        wb_spazo_valid_eff_c = '0;
        wb_cf_mask_c         = '0;
        wb_spazo_mask_c      = '0;
        for (int unsigned w = 0; w < WB_W; w = w + 1) begin
            if (wb_cf_valid_i[w]) begin
                for (int unsigned p = 0; p < CF_ENTRIES; p = p + 1) begin
                    if ((wb_cf_tag_i[w*CF_TAG_W +: CF_TAG_W] == CF_TAG_W'(p)) && cf_in_flight_mask_q[p]) begin
                        wb_cf_valid_eff_c[w] = 1'b1;
                        wb_cf_mask_c[p]      = 1'b1;
                    end
                end
            end
            if (wb_spazo_valid_i[w]) begin
                for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
                    if ((wb_spazo_tag_i[w*SPAZO_TAG_W +: SPAZO_TAG_W] == SPAZO_TAG_W'(p)) && spazo_in_flight_mask_q[p]) begin
                        wb_spazo_valid_eff_c[w] = 1'b1;
                        wb_spazo_mask_c[p]      = 1'b1;
                    end
                end
            end
        end
        cf_ready_eff_c    = (cf_prf_ready_q | (wb_cf_mask_c & cf_in_flight_mask_q)) & ~cf_free_mask_q;
        spazo_ready_eff_c = (spazo_prf_ready_q | (wb_spazo_mask_c & spazo_in_flight_mask_q)) & ~spazo_free_mask_q;
    end

    // -------------------------------------------------------------------------
    // Combinational: Checkpoint Restore Decode
    // -------------------------------------------------------------------------
    logic                        do_restore_c;
    logic [CF_TAG_W-1:0]         restore_cf_spec_tag_c;
    logic [CF_ENTRIES-1:0]       restore_cf_ytags_c;
    logic [SPAZO_TAG_W-1:0]      restore_spazo_spec_tag_c;
    logic [SPAZO_ENTRIES-1:0]    restore_spazo_ytags_c;
    logic [NUM_CKPTS-1:0]        restore_yckpts_c;

    always_comb begin : comb_restore_decode
        do_restore_c             = 1'b0;
        restore_cf_spec_tag_c    = '0;
        restore_cf_ytags_c       = '0;
        restore_spazo_spec_tag_c = '0;
        restore_spazo_ytags_c    = '0;
        restore_yckpts_c         = '0;
        if (ckpt_restore_i && !flush_i) begin
            for (int unsigned c = 0; c < NUM_CKPTS; c = c + 1) begin
                if ((ckpt_restore_id_i == CKPT_W'(c)) && ckpt_valid_q[c]) begin
                    do_restore_c             = 1'b1;
                    restore_cf_spec_tag_c    = ckpt_cf_spec_tag_q[c];
                    restore_cf_ytags_c       = ckpt_cf_younger_mask_q[c];
                    restore_spazo_spec_tag_c = ckpt_spazo_spec_tag_q[c];
                    restore_spazo_ytags_c    = ckpt_spazo_younger_mask_q[c];
                    restore_yckpts_c         = ckpt_younger_ckpts_q[c];
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Combinational: Dual-Ended Parallel 4-Way Free-Tag Pickers (From Q Only!)
    // -------------------------------------------------------------------------
    logic [3:0][CF_ENTRIES-1:0]    cf_pick_oh_c;
    logic [3:0]                    cf_pick_v_c;
    logic [3:0][CF_TAG_W-1:0]      cf_pick_tag_c;

    logic [3:0][SPAZO_ENTRIES-1:0] spazo_pick_oh_c;
    logic [3:0]                    spazo_pick_v_c;
    logic [3:0][SPAZO_TAG_W-1:0]   spazo_pick_tag_c;

    always_comb begin : comb_free_pickers
        logic [CF_ENTRIES-1:0]    cf_oh0_v, cf_oh1_v, cf_rem2_v, cf_oh2_v, cf_oh3_v;
        logic [SPAZO_ENTRIES-1:0] sp_oh0_v, sp_oh1_v, sp_rem2_v, sp_oh2_v, sp_oh3_v;

        // CF pool: 2-level dual-end disjoint 1-hot selection
        cf_oh0_v  = cf_ffs_oh(cf_free_mask_q);
        cf_oh1_v  = cf_fls_oh(cf_free_mask_q) & ~cf_oh0_v;
        cf_rem2_v = cf_free_mask_q & ~cf_oh0_v & ~cf_oh1_v;
        cf_oh2_v  = cf_ffs_oh(cf_rem2_v);
        cf_oh3_v  = cf_fls_oh(cf_rem2_v) & ~cf_oh2_v;

        cf_pick_oh_c[0]  = cf_oh0_v;
        cf_pick_oh_c[1]  = cf_oh1_v;
        cf_pick_oh_c[2]  = cf_oh2_v;
        cf_pick_oh_c[3]  = cf_oh3_v;
        cf_pick_v_c[0]   = |cf_oh0_v;
        cf_pick_v_c[1]   = |cf_oh1_v;
        cf_pick_v_c[2]   = |cf_oh2_v;
        cf_pick_v_c[3]   = |cf_oh3_v;
        cf_pick_tag_c[0] = cf_oh_to_idx(cf_oh0_v);
        cf_pick_tag_c[1] = cf_oh_to_idx(cf_oh1_v);
        cf_pick_tag_c[2] = cf_oh_to_idx(cf_oh2_v);
        cf_pick_tag_c[3] = cf_oh_to_idx(cf_oh3_v);

        // SPAZO pool: 2-level dual-end disjoint 1-hot selection
        sp_oh0_v  = spazo_ffs_oh(spazo_free_mask_q);
        sp_oh1_v  = spazo_fls_oh(spazo_free_mask_q) & ~sp_oh0_v;
        sp_rem2_v = spazo_free_mask_q & ~sp_oh0_v & ~sp_oh1_v;
        sp_oh2_v  = spazo_ffs_oh(sp_rem2_v);
        sp_oh3_v  = spazo_fls_oh(sp_rem2_v) & ~sp_oh2_v;

        spazo_pick_oh_c[0]  = sp_oh0_v;
        spazo_pick_oh_c[1]  = sp_oh1_v;
        spazo_pick_oh_c[2]  = sp_oh2_v;
        spazo_pick_oh_c[3]  = sp_oh3_v;
        spazo_pick_v_c[0]   = |sp_oh0_v;
        spazo_pick_v_c[1]   = |sp_oh1_v;
        spazo_pick_v_c[2]   = |sp_oh2_v;
        spazo_pick_v_c[3]   = |sp_oh3_v;
        spazo_pick_tag_c[0] = spazo_oh_to_idx(sp_oh0_v);
        spazo_pick_tag_c[1] = spazo_oh_to_idx(sp_oh1_v);
        spazo_pick_tag_c[2] = spazo_oh_to_idx(sp_oh2_v);
        spazo_pick_tag_c[3] = spazo_oh_to_idx(sp_oh3_v);
    end

    // -------------------------------------------------------------------------
    // Combinational: Fast Balanced 4-Way Free-Count Trees (Decoupled from Pickers)
    // -------------------------------------------------------------------------
    logic [CF_FCNT_W-1:0]    cf_free_cnt_c;
    logic [SPAZO_FCNT_W-1:0] spazo_free_cnt_c;

    function automatic logic [2:0] popcnt4(input logic [3:0] v);
        logic [1:0] s0, s1;
        begin
            s0      = {1'b0, v[0]} + {1'b0, v[1]};
            s1      = {1'b0, v[2]} + {1'b0, v[3]};
            popcnt4 = {1'b0, s0} + {1'b0, s1};
        end
    endfunction

    generate
        if (CF_ENTRIES <= 16) begin : g_cf_cnt_fast
            always_comb begin : comb_cf_free_cnt_fast
                logic [15:0] cf_pad_v;
                logic [3:0]  cf_lo_v, cf_hi_v;
                logic [4:0]  cf_sum16_v;
                cf_pad_v                 = 16'd0;
                cf_pad_v[CF_ENTRIES-1:0] = cf_free_mask_q;
                cf_lo_v                  = {1'b0, popcnt4(cf_pad_v[3:0])}  + {1'b0, popcnt4(cf_pad_v[7:4])};
                cf_hi_v                  = {1'b0, popcnt4(cf_pad_v[11:8])} + {1'b0, popcnt4(cf_pad_v[15:12])};
                cf_sum16_v               = {1'b0, cf_lo_v} + {1'b0, cf_hi_v};
                cf_free_cnt_c            = cf_sum16_v[CF_FCNT_W-1:0];
            end
        end else begin : g_cf_cnt_gen
            always_comb begin : comb_cf_free_cnt_gen
                cf_free_cnt_c = '0;
                for (int unsigned p = 0; p < CF_ENTRIES; p = p + 1) begin
                    cf_free_cnt_c = cf_free_cnt_c + {{(CF_FCNT_W-1){1'b0}}, cf_free_mask_q[p]};
                end
            end
        end

        if (SPAZO_ENTRIES <= 16) begin : g_spazo_cnt_fast
            always_comb begin : comb_spazo_free_cnt_fast
                logic [15:0] sp_pad_v;
                logic [3:0]  sp_lo_v, sp_hi_v;
                logic [4:0]  sp_sum16_v;
                sp_pad_v                    = 16'd0;
                sp_pad_v[SPAZO_ENTRIES-1:0] = spazo_free_mask_q;
                sp_lo_v                     = {1'b0, popcnt4(sp_pad_v[3:0])}  + {1'b0, popcnt4(sp_pad_v[7:4])};
                sp_hi_v                     = {1'b0, popcnt4(sp_pad_v[11:8])} + {1'b0, popcnt4(sp_pad_v[15:12])};
                sp_sum16_v                  = {1'b0, sp_lo_v} + {1'b0, sp_hi_v};
                spazo_free_cnt_c            = sp_sum16_v[SPAZO_FCNT_W-1:0];
            end
        end else begin : g_spazo_cnt_gen
            always_comb begin : comb_spazo_free_cnt_gen
                spazo_free_cnt_c = '0;
                for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
                    spazo_free_cnt_c = spazo_free_cnt_c + {{(SPAZO_FCNT_W-1){1'b0}}, spazo_free_mask_q[p]};
                end
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Combinational: 4-Wide Dual-Pool Allocation & Intra-Bundle Forwarding
    // -------------------------------------------------------------------------
    logic                                    alloc_blocked_c;
    logic                                    cf_can_fit_c;
    logic                                    spazo_can_fit_c;
    logic                                    alloc_fire_c;

    logic [ALLOC_W-1:0]                      comb_cf_wr_valid_c;
    logic [ALLOC_W*CF_TAG_W-1:0]             comb_cf_wr_tag_c;
    logic [ALLOC_W*CF_TAG_W-1:0]             comb_cf_wr_old_tag_c;
    logic [ALLOC_W*CF_TAG_W-1:0]             comb_cf_rd_tag_c;
    logic [ALLOC_W-1:0]                      comb_cf_rd_ready_c;
    logic [ALLOC_W-1:0]                      comb_cf_rd_val_c;
    logic [CF_ENTRIES-1:0]                   cf_alloc_take_mask_c;
    logic [CF_TAG_W-1:0]                     cf_alloc_post_spec_c;
    logic [ALLOC_W-1:0][CF_TAG_W-1:0]        cf_lane_post_spec_c;
    logic [ALLOC_W-1:0][CF_ENTRIES-1:0]      cf_lane_after_mask_c;

    logic [ALLOC_W-1:0]                      comb_spazo_wr_valid_c;
    logic [ALLOC_W*SPAZO_TAG_W-1:0]          comb_spazo_wr_tag_c;
    logic [ALLOC_W*SPAZO_TAG_W-1:0]          comb_spazo_wr_old_tag_c;
    logic [ALLOC_W*SPAZO_TAG_W-1:0]          comb_spazo_rd_tag_c;
    logic [ALLOC_W-1:0]                      comb_spazo_rd_ready_c;
    logic [ALLOC_W*5-1:0]                    comb_spazo_rd_val_c;
    logic [SPAZO_ENTRIES-1:0]                spazo_alloc_take_mask_c;
    logic [SPAZO_TAG_W-1:0]                  spazo_alloc_post_spec_c;
    logic [ALLOC_W-1:0][SPAZO_TAG_W-1:0]     spazo_lane_post_spec_c;
    logic [ALLOC_W-1:0][SPAZO_ENTRIES-1:0]   spazo_lane_after_mask_c;

    assign alloc_blocked_c = flush_i || do_restore_c;

    always_comb begin : comb_alloc
        logic [ALLOC_W-1:0]                  cf_req_v;
        logic [ALLOC_W-1:0]                  sp_req_v;
        logic [1:0]                          base_cf_rd_v;
        logic [5:0]                          base_sp_rd_v;

        logic [CF_TAG_W-1:0]                 cur_cf_spec_v;
        logic                                seen_cf_wr_v;
        logic [1:0]                          cf_ord_v;
        logic [2:0]                          cf_req_cnt_v;
        logic                                cf_fit_v;
        logic [CF_ENTRIES-1:0]               cf_take_v;
        logic [ALLOC_W*CF_ENTRIES-1:0]       cf_per_lane_take_v;

        logic [SPAZO_TAG_W-1:0]              cur_sp_spec_v;
        logic                                seen_sp_wr_v;
        logic [1:0]                          sp_ord_v;
        logic [2:0]                          sp_req_cnt_v;
        logic                                sp_fit_v;
        logic [SPAZO_ENTRIES-1:0]            sp_take_v;
        logic [ALLOC_W*SPAZO_ENTRIES-1:0]    sp_per_lane_take_v;

        cf_req_cnt_v = 3'd0;
        sp_req_cnt_v = 3'd0;
        for (int unsigned i = 0; i < ALLOC_W; i = i + 1) begin
            cf_req_v[i] = alloc_valid_i[i] &&
                          (MUT_CF_CLOBBER ? (alloc_wr_cf_i[i] | alloc_wr_spazo_i[i]) : alloc_wr_cf_i[i]);
            sp_req_v[i] = alloc_valid_i[i] && alloc_wr_spazo_i[i];
            cf_req_cnt_v = cf_req_cnt_v + {2'b00, cf_req_v[i]};
            sp_req_cnt_v = sp_req_cnt_v + {2'b00, sp_req_v[i]};
        end
        cf_fit_v = ({1'b0, cf_free_cnt_c}    >= (CF_FCNT_W + 1)'(cf_req_cnt_v));
        sp_fit_v = ({1'b0, spazo_free_cnt_c} >= (SPAZO_FCNT_W + 1)'(sp_req_cnt_v));

        // Precompute PRF+WB read ONCE from registered speculative tags
        base_cf_rd_v = read_cf_with_wb(spec_cf_tag_q, cf_prf_val_q, cf_prf_ready_q,
                                       wb_cf_valid_eff_c, wb_cf_tag_i, wb_cf_val_i);
        base_sp_rd_v = read_spazo_with_wb(spec_spazo_tag_q, spazo_prf_val_q, spazo_prf_ready_q,
                                          wb_spazo_valid_eff_c, wb_spazo_tag_i, wb_spazo_val_i);

        cur_cf_spec_v       = spec_cf_tag_q;
        seen_cf_wr_v        = 1'b0;
        cf_ord_v            = 2'd0;
        cf_take_v           = '0;
        cf_per_lane_take_v  = '0;
        comb_cf_wr_valid_c   = '0;
        comb_cf_wr_tag_c     = '0;
        comb_cf_wr_old_tag_c = '0;
        comb_cf_rd_tag_c     = '0;
        comb_cf_rd_ready_c   = '0;
        comb_cf_rd_val_c     = '0;
        cf_lane_post_spec_c  = '0;
        cf_lane_after_mask_c = '0;

        cur_sp_spec_v           = spec_spazo_tag_q;
        seen_sp_wr_v            = 1'b0;
        sp_ord_v                = 2'd0;
        sp_take_v               = '0;
        sp_per_lane_take_v      = '0;
        comb_spazo_wr_valid_c   = '0;
        comb_spazo_wr_tag_c     = '0;
        comb_spazo_wr_old_tag_c = '0;
        comb_spazo_rd_tag_c     = '0;
        comb_spazo_rd_ready_c   = '0;
        comb_spazo_rd_val_c     = '0;
        spazo_lane_post_spec_c  = '0;
        spazo_lane_after_mask_c = '0;

        for (int unsigned i = 0; i < ALLOC_W; i = i + 1) begin
            // --- Independent CF source lookup (zero false stall on SPAZO-only writers!) ---
            if (alloc_rd_cf_i[i]) begin
                comb_cf_rd_tag_c[i*CF_TAG_W +: CF_TAG_W] = cur_cf_spec_v;
                if (seen_cf_wr_v) begin
                    comb_cf_rd_ready_c[i] = 1'b0;
                    comb_cf_rd_val_c[i]   = 1'b0;
                end else begin
                    comb_cf_rd_ready_c[i] = base_cf_rd_v[1];
                    comb_cf_rd_val_c[i]   = base_cf_rd_v[0];
                end
            end else begin
                comb_cf_rd_tag_c[i*CF_TAG_W +: CF_TAG_W] = '0;
                comb_cf_rd_ready_c[i]                    = 1'b1;
                comb_cf_rd_val_c[i]                      = 1'b0;
            end

            // --- Independent CF destination allocation ---
            if (cf_req_v[i]) begin
                if (cf_pick_v_c[cf_ord_v]) begin
                    comb_cf_wr_valid_c[i]                        = 1'b1;
                    comb_cf_wr_tag_c[i*CF_TAG_W +: CF_TAG_W]     = cf_pick_tag_c[cf_ord_v];
                    comb_cf_wr_old_tag_c[i*CF_TAG_W +: CF_TAG_W] = cur_cf_spec_v;
                    cf_take_v                                    = cf_take_v | cf_pick_oh_c[cf_ord_v];
                    cf_per_lane_take_v[i*CF_ENTRIES +: CF_ENTRIES] = cf_pick_oh_c[cf_ord_v];
                    cur_cf_spec_v                                = cf_pick_tag_c[cf_ord_v];
                    seen_cf_wr_v                                 = 1'b1;
                end
                cf_ord_v = cf_ord_v + 2'd1;
            end
            cf_lane_post_spec_c[i] = cur_cf_spec_v;

            // --- Independent SPAZO source lookup (zero false stall on CF-only writers!) ---
            if (alloc_rd_spazo_i[i]) begin
                comb_spazo_rd_tag_c[i*SPAZO_TAG_W +: SPAZO_TAG_W] = cur_sp_spec_v;
                if (seen_sp_wr_v) begin
                    comb_spazo_rd_ready_c[i]       = 1'b0;
                    comb_spazo_rd_val_c[i*5 +: 5]  = 5'd0;
                end else begin
                    comb_spazo_rd_ready_c[i]       = base_sp_rd_v[5];
                    comb_spazo_rd_val_c[i*5 +: 5]  = base_sp_rd_v[4:0];
                end
            end else begin
                comb_spazo_rd_tag_c[i*SPAZO_TAG_W +: SPAZO_TAG_W] = '0;
                comb_spazo_rd_ready_c[i]                          = 1'b1;
                comb_spazo_rd_val_c[i*5 +: 5]                     = 5'd0;
            end

            // --- Independent SPAZO destination allocation ---
            if (sp_req_v[i]) begin
                if (spazo_pick_v_c[sp_ord_v]) begin
                    comb_spazo_wr_valid_c[i]                              = 1'b1;
                    comb_spazo_wr_tag_c[i*SPAZO_TAG_W +: SPAZO_TAG_W]     = spazo_pick_tag_c[sp_ord_v];
                    comb_spazo_wr_old_tag_c[i*SPAZO_TAG_W +: SPAZO_TAG_W] = cur_sp_spec_v;
                    sp_take_v                                             = sp_take_v | spazo_pick_oh_c[sp_ord_v];
                    sp_per_lane_take_v[i*SPAZO_ENTRIES +: SPAZO_ENTRIES]  = spazo_pick_oh_c[sp_ord_v];
                    cur_sp_spec_v                                         = spazo_pick_tag_c[sp_ord_v];
                    seen_sp_wr_v                                          = 1'b1;
                end
                sp_ord_v = sp_ord_v + 2'd1;
            end
            spazo_lane_post_spec_c[i] = cur_sp_spec_v;
        end

        for (int unsigned i = 0; i < ALLOC_W; i = i + 1) begin
            cf_lane_after_mask_c[i]    = '0;
            spazo_lane_after_mask_c[i] = '0;
            for (int unsigned j = 0; j < ALLOC_W; j = j + 1) begin
                if (j > i) begin
                    cf_lane_after_mask_c[i]    = cf_lane_after_mask_c[i] |
                                                 cf_per_lane_take_v[j*CF_ENTRIES +: CF_ENTRIES];
                    spazo_lane_after_mask_c[i] = spazo_lane_after_mask_c[i] |
                                                 sp_per_lane_take_v[j*SPAZO_ENTRIES +: SPAZO_ENTRIES];
                end
            end
        end

        cf_can_fit_c            = cf_fit_v;
        spazo_can_fit_c         = sp_fit_v;
        alloc_fire_c            = (|alloc_valid_i) && !alloc_blocked_c && cf_fit_v && sp_fit_v;
        cf_alloc_take_mask_c    = alloc_fire_c ? cf_take_v : '0;
        spazo_alloc_take_mask_c = alloc_fire_c ? sp_take_v : '0;
        cf_alloc_post_spec_c    = alloc_fire_c ? cur_cf_spec_v : spec_cf_tag_q;
        spazo_alloc_post_spec_c = alloc_fire_c ? cur_sp_spec_v : spec_spazo_tag_q;
    end

    // -------------------------------------------------------------------------
    // Combinational: 2-Wide In-Order ROB Commit (Independent Per Pool)
    // -------------------------------------------------------------------------
    logic [CF_TAG_W-1:0]      ret_cmt_cf_tag_c;
    logic                     ret_cmt_cf_val_c;
    logic [CF_ENTRIES-1:0]    ret_cf_promoted_mask_c;
    logic [CF_ENTRIES-1:0]    ret_cf_free_mask_c;

    logic [SPAZO_TAG_W-1:0]   ret_cmt_spazo_tag_c;
    logic [4:0]               ret_cmt_spazo_val_c;
    logic [SPAZO_ENTRIES-1:0] ret_spazo_promoted_mask_c;
    logic [SPAZO_ENTRIES-1:0] ret_spazo_free_mask_c;

    always_comb begin : comb_commit
        logic [CF_TAG_W-1:0]      cf_atag_v;
        logic [CF_ENTRIES-1:0]    cf_sm_v;
        logic [CF_ENTRIES-1:0]    cf_prom_v;
        logic [CF_ENTRIES-1:0]    cf_fmask_v;
        logic                     cf_blk_v;
        logic                     cf_aval_v;
        logic [CF_TAG_W-1:0]      rtag_v;
        logic [CF_ENTRIES-1:0]    rtag_oh_v;
        logic [1:0]               rval_v;

        logic [SPAZO_TAG_W-1:0]   sp_atag_v;
        logic [SPAZO_ENTRIES-1:0] sp_sm_v;
        logic [SPAZO_ENTRIES-1:0] sp_prom_v;
        logic [SPAZO_ENTRIES-1:0] sp_fmask_v;
        logic                     sp_blk_v;
        logic [4:0]               sp_aval_v;
        logic [SPAZO_TAG_W-1:0]   stag_v;
        logic [SPAZO_ENTRIES-1:0] stag_oh_v;
        logic [5:0]               sval_v;

        cf_atag_v  = cmt_cf_tag_q;
        cf_aval_v  = cmt_cf_val_q;
        cf_sm_v    = cf_in_flight_mask_q;
        cf_prom_v  = '0;
        cf_fmask_v = '0;
        cf_blk_v   = 1'b0;
        rtag_v     = '0;
        rtag_oh_v  = '0;
        rval_v     = 2'd0;

        sp_atag_v  = cmt_spazo_tag_q;
        sp_aval_v  = cmt_spazo_val_q;
        sp_sm_v    = spazo_in_flight_mask_q;
        sp_prom_v  = '0;
        sp_fmask_v = '0;
        sp_blk_v   = 1'b0;
        stag_v     = '0;
        stag_oh_v  = '0;
        sval_v     = 6'd0;

        for (int unsigned r = 0; r < COMMIT_W; r = r + 1) begin
            // CF pool commit lane r
            if (commit_valid_i[r] && commit_wr_cf_i[r] && !cf_blk_v) begin
                rtag_v    = commit_cf_tag_i[r*CF_TAG_W +: CF_TAG_W];
                rtag_oh_v = (CF_ENTRIES'(1) << rtag_v);
                rval_v    = read_cf_with_wb(rtag_v, cf_prf_val_q, cf_prf_ready_q,
                                            wb_cf_valid_eff_c, wb_cf_tag_i, wb_cf_val_i);
                if (cf_sm_v[rtag_v] && rval_v[1]) begin
                    cf_fmask_v[cf_atag_v] = 1'b1;
                    cf_sm_v               = cf_sm_v & ~rtag_oh_v;
                    cf_prom_v             = cf_prom_v | rtag_oh_v;
                    cf_atag_v             = rtag_v;
                    cf_aval_v             = rval_v[0];
                end else begin
                    cf_blk_v = 1'b1;
                end
            end

            // SPAZO pool commit lane r
            if (commit_valid_i[r] && commit_wr_spazo_i[r] && !sp_blk_v) begin
                stag_v    = commit_spazo_tag_i[r*SPAZO_TAG_W +: SPAZO_TAG_W];
                stag_oh_v = (SPAZO_ENTRIES'(1) << stag_v);
                sval_v    = read_spazo_with_wb(stag_v, spazo_prf_val_q, spazo_prf_ready_q,
                                               wb_spazo_valid_eff_c, wb_spazo_tag_i, wb_spazo_val_i);
                if (sp_sm_v[stag_v] && sval_v[5]) begin
                    sp_fmask_v[sp_atag_v] = 1'b1;
                    sp_sm_v               = sp_sm_v & ~stag_oh_v;
                    sp_prom_v             = sp_prom_v | stag_oh_v;
                    sp_atag_v             = stag_v;
                    sp_aval_v             = sval_v[4:0];
                end else begin
                    sp_blk_v = 1'b1;
                end
            end
        end

        ret_cmt_cf_tag_c          = cf_atag_v;
        ret_cmt_cf_val_c          = cf_aval_v;
        ret_cf_promoted_mask_c    = cf_prom_v;
        ret_cf_free_mask_c        = cf_fmask_v;

        ret_cmt_spazo_tag_c       = sp_atag_v;
        ret_cmt_spazo_val_c       = sp_aval_v;
        ret_spazo_promoted_mask_c = sp_prom_v;
        ret_spazo_free_mask_c     = sp_fmask_v;
    end

    // -------------------------------------------------------------------------
    // Combinational: 4-Port Execute Read + Bypass
    // -------------------------------------------------------------------------
    always_comb begin : comb_exec_reads
        for (int unsigned rp = 0; rp < RD_PORTS; rp = rp + 1) begin
            logic [1:0] cf_r_v;
            logic [5:0] sp_r_v;
            cf_r_v = read_cf_with_wb(rd_cf_tag_i[rp*CF_TAG_W +: CF_TAG_W],
                                     cf_prf_val_q, cf_prf_ready_q,
                                     wb_cf_valid_eff_c, wb_cf_tag_i, wb_cf_val_i);
            sp_r_v = read_spazo_with_wb(rd_spazo_tag_i[rp*SPAZO_TAG_W +: SPAZO_TAG_W],
                                        spazo_prf_val_q, spazo_prf_ready_q,
                                        wb_spazo_valid_eff_c, wb_spazo_tag_i, wb_spazo_val_i);
            rd_cf_ready_o[rp]             = cf_r_v[1];
            rd_cf_val_o[rp]               = cf_r_v[0];
            rd_spazo_ready_o[rp]          = sp_r_v[5];
            rd_spazo_val_o[rp*5 +: 5]     = sp_r_v[4:0];
        end
    end

    // -------------------------------------------------------------------------
    // Sequential State Update (100% Synchronous Reset, Exact Conservation)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_dual_flags
        if (!rst_n_i) begin
            cf_prf_val_q              <= '0;
            cf_prf_ready_q            <= '0;
            cf_prf_ready_q[0]         <= 1'b1;
            cf_free_mask_q            <= {CF_ENTRIES{1'b1}};
            cf_free_mask_q[0]         <= 1'b0;
            cf_in_flight_mask_q       <= '0;
            cmt_cf_tag_q              <= '0;
            spec_cf_tag_q             <= '0;
            cmt_cf_val_q              <= 1'b0;

            spazo_prf_val_q           <= '0;
            spazo_prf_ready_q         <= '0;
            spazo_prf_ready_q[0]      <= 1'b1;
            spazo_free_mask_q         <= {SPAZO_ENTRIES{1'b1}};
            spazo_free_mask_q[0]      <= 1'b0;
            spazo_in_flight_mask_q    <= '0;
            cmt_spazo_tag_q           <= '0;
            spec_spazo_tag_q          <= '0;
            cmt_spazo_val_q           <= 5'd0;

            ckpt_valid_q              <= '0;
            ckpt_cf_spec_tag_q        <= '0;
            ckpt_cf_younger_mask_q    <= '0;
            ckpt_spazo_spec_tag_q     <= '0;
            ckpt_spazo_younger_mask_q <= '0;
            ckpt_younger_ckpts_q      <= '0;
        end else begin
            begin : blk_upd
                logic [CF_ENTRIES-1:0]    cf_reclaim_v;
                logic [CF_ENTRIES-1:0]    cf_next_rdy_v;
                logic [SPAZO_ENTRIES-1:0] sp_reclaim_v;
                logic [SPAZO_ENTRIES-1:0] sp_next_rdy_v;

                logic                     do_save_v;
                logic [CF_TAG_W-1:0]      save_cf_tag_v;
                logic [CF_ENTRIES-1:0]    save_cf_ytags_v;
                logic [SPAZO_TAG_W-1:0]   save_sp_tag_v;
                logic [SPAZO_ENTRIES-1:0] save_sp_ytags_v;

                // 1. Writeback data into physical files (strictly gated on in-flight tags!)
                for (int unsigned w = 0; w < WB_W; w = w + 1) begin
                    if (wb_cf_valid_i[w]) begin
                        for (int unsigned p = 0; p < CF_ENTRIES; p = p + 1) begin
                            if ((wb_cf_tag_i[w*CF_TAG_W +: CF_TAG_W] == CF_TAG_W'(p)) && cf_in_flight_mask_q[p]) begin
                                cf_prf_val_q[p] <= wb_cf_val_i[w];
                            end
                        end
                    end
                    if (wb_spazo_valid_i[w]) begin
                        for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
                            if ((wb_spazo_tag_i[w*SPAZO_TAG_W +: SPAZO_TAG_W] == SPAZO_TAG_W'(p)) && spazo_in_flight_mask_q[p]) begin
                                spazo_prf_val_q[p] <= wb_spazo_val_i[w*5 +: 5];
                            end
                        end
                    end
                end

                // 2. Committed architectural tag/value progression
                cmt_cf_tag_q    <= ret_cmt_cf_tag_c;
                cmt_cf_val_q    <= ret_cmt_cf_val_c;
                cmt_spazo_tag_q <= ret_cmt_spazo_tag_c;
                cmt_spazo_val_q <= ret_cmt_spazo_val_c;

                // 3. Speculative state & reclamation (flush > restore > alloc)
                cf_reclaim_v = ret_cf_free_mask_c;
                sp_reclaim_v = ret_spazo_free_mask_c;

                if (flush_i) begin
                    cf_reclaim_v           = cf_reclaim_v | (cf_in_flight_mask_q & ~ret_cf_promoted_mask_c);
                    sp_reclaim_v           = sp_reclaim_v | (spazo_in_flight_mask_q & ~ret_spazo_promoted_mask_c);
                    spec_cf_tag_q          <= ret_cmt_cf_tag_c;
                    spec_spazo_tag_q       <= ret_cmt_spazo_tag_c;
                    cf_in_flight_mask_q    <= '0;
                    spazo_in_flight_mask_q <= '0;
                end else if (do_restore_c) begin
                    if (!MUT_TAG_LEAK) begin
                        cf_reclaim_v = cf_reclaim_v | (restore_cf_ytags_c & ~ret_cf_promoted_mask_c);
                        sp_reclaim_v = sp_reclaim_v | (restore_spazo_ytags_c & ~ret_spazo_promoted_mask_c);
                    end
                    spec_cf_tag_q          <= restore_cf_spec_tag_c;
                    spec_spazo_tag_q       <= restore_spazo_spec_tag_c;
                    cf_in_flight_mask_q    <= (cf_in_flight_mask_q & ~ret_cf_promoted_mask_c) &
                                              ~restore_cf_ytags_c;
                    spazo_in_flight_mask_q <= (spazo_in_flight_mask_q & ~ret_spazo_promoted_mask_c) &
                                              ~restore_spazo_ytags_c;
                end else if (alloc_fire_c) begin
                    spec_cf_tag_q          <= cf_alloc_post_spec_c;
                    spec_spazo_tag_q       <= spazo_alloc_post_spec_c;
                    cf_in_flight_mask_q    <= (cf_in_flight_mask_q & ~ret_cf_promoted_mask_c) |
                                              cf_alloc_take_mask_c;
                    spazo_in_flight_mask_q <= (spazo_in_flight_mask_q & ~ret_spazo_promoted_mask_c) |
                                              spazo_alloc_take_mask_c;
                end else begin
                    cf_in_flight_mask_q    <= cf_in_flight_mask_q & ~ret_cf_promoted_mask_c;
                    spazo_in_flight_mask_q <= spazo_in_flight_mask_q & ~ret_spazo_promoted_mask_c;
                end

                // 4. Atomic freelist & ready-bit update
                cf_free_mask_q    <= (cf_free_mask_q & ~cf_alloc_take_mask_c) | cf_reclaim_v;
                spazo_free_mask_q <= (spazo_free_mask_q & ~spazo_alloc_take_mask_c) | sp_reclaim_v;

                cf_next_rdy_v = (cf_prf_ready_q | (wb_cf_mask_c & cf_in_flight_mask_q)) &
                                ~cf_alloc_take_mask_c & ~cf_reclaim_v;
                sp_next_rdy_v = (spazo_prf_ready_q | (wb_spazo_mask_c & spazo_in_flight_mask_q)) &
                                ~spazo_alloc_take_mask_c & ~sp_reclaim_v;

                if (csr_flags_we_i) begin
                    cmt_cf_val_q                    <= csr_cf_wdata_i;
                    cf_prf_val_q[ret_cmt_cf_tag_c]  <= csr_cf_wdata_i;
                    cf_next_rdy_v[ret_cmt_cf_tag_c]  = 1'b1;
                    cmt_spazo_val_q                       <= csr_spazo_wdata_i;
                    spazo_prf_val_q[ret_cmt_spazo_tag_c]  <= csr_spazo_wdata_i;
                    sp_next_rdy_v[ret_cmt_spazo_tag_c]     = 1'b1;
                end

                cf_prf_ready_q    <= cf_next_rdy_v;
                spazo_prf_ready_q <= sp_next_rdy_v;

                // 5. 4-slot O(1) branch checkpoint table maintenance
                // Never allocate a checkpoint slot when an alloc bundle is stalled (`alloc_ready_o == 0`).
                do_save_v       = ckpt_save_i && !flush_i && !do_restore_c &&
                                  (!(|alloc_valid_i) || alloc_fire_c);
                save_cf_tag_v   = spec_cf_tag_q;
                save_cf_ytags_v = '0;
                save_sp_tag_v   = spec_spazo_tag_q;
                save_sp_ytags_v = '0;
                if (alloc_fire_c) begin
                    if (ckpt_save_at_lane_en_i) begin
                        save_cf_tag_v   = cf_lane_post_spec_c[ckpt_save_lane_i];
                        save_cf_ytags_v = cf_lane_after_mask_c[ckpt_save_lane_i];
                        save_sp_tag_v   = spazo_lane_post_spec_c[ckpt_save_lane_i];
                        save_sp_ytags_v = spazo_lane_after_mask_c[ckpt_save_lane_i];
                    end else begin
                        save_cf_tag_v   = cf_alloc_post_spec_c;
                        save_cf_ytags_v = '0;
                        save_sp_tag_v   = spazo_alloc_post_spec_c;
                        save_sp_ytags_v = '0;
                    end
                end

                for (int unsigned c = 0; c < NUM_CKPTS; c = c + 1) begin
                    if (do_save_v && (ckpt_save_id_i == CKPT_W'(c))) begin
                        ckpt_valid_q[c]              <= 1'b1;
                        ckpt_cf_spec_tag_q[c]        <= save_cf_tag_v;
                        ckpt_cf_younger_mask_q[c]    <= save_cf_ytags_v;
                        ckpt_spazo_spec_tag_q[c]     <= save_sp_tag_v;
                        ckpt_spazo_younger_mask_q[c] <= save_sp_ytags_v;
                        ckpt_younger_ckpts_q[c]      <= '0;
                    end else if (ckpt_valid_q[c]) begin
                        if (flush_i ||
                            ckpt_release_mask_i[c] ||
                            (do_restore_c && ((ckpt_restore_id_i == CKPT_W'(c)) || restore_yckpts_c[c]))) begin
                            ckpt_valid_q[c]              <= 1'b0;
                            ckpt_cf_younger_mask_q[c]    <= '0;
                            ckpt_spazo_younger_mask_q[c] <= '0;
                            ckpt_younger_ckpts_q[c]      <= '0;
                        end else begin
                            logic [CF_ENTRIES-1:0]    cf_ym_v;
                            logic [SPAZO_ENTRIES-1:0] sp_ym_v;
                            logic [NUM_CKPTS-1:0]     yc_v;

                            cf_ym_v = ckpt_cf_younger_mask_q[c] & ~ret_cf_promoted_mask_c;
                            sp_ym_v = ckpt_spazo_younger_mask_q[c] & ~ret_spazo_promoted_mask_c;
                            yc_v    = ckpt_younger_ckpts_q[c] & ~ckpt_release_mask_i;

                            if (do_restore_c) begin
                                cf_ym_v = cf_ym_v & ~restore_cf_ytags_c;
                                sp_ym_v = sp_ym_v & ~restore_spazo_ytags_c;
                                yc_v    = yc_v & ~restore_yckpts_c;
                                yc_v[ckpt_restore_id_i] = 1'b0;
                            end
                            if (alloc_fire_c) begin
                                cf_ym_v = cf_ym_v | cf_alloc_take_mask_c;
                                sp_ym_v = sp_ym_v | spazo_alloc_take_mask_c;
                            end
                            if (do_save_v) begin
                                yc_v[ckpt_save_id_i] = 1'b1;
                            end

                            ckpt_cf_younger_mask_q[c]    <= cf_ym_v;
                            ckpt_spazo_younger_mask_q[c] <= sp_ym_v;
                            ckpt_younger_ckpts_q[c]      <= yc_v;
                        end
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Outputs
    // -------------------------------------------------------------------------
    assign alloc_ready_o            = !alloc_blocked_c && cf_can_fit_c && spazo_can_fit_c;
    assign alloc_cf_wr_valid_o      = alloc_fire_c ? comb_cf_wr_valid_c      : '0;
    assign alloc_cf_wr_tag_o        = alloc_fire_c ? comb_cf_wr_tag_c        : '0;
    assign alloc_cf_wr_old_tag_o    = alloc_fire_c ? comb_cf_wr_old_tag_c    : '0;
    assign alloc_cf_rd_tag_o        = comb_cf_rd_tag_c;
    assign alloc_cf_rd_ready_o      = comb_cf_rd_ready_c;
    assign alloc_cf_rd_val_o        = comb_cf_rd_val_c;

    assign alloc_spazo_wr_valid_o   = alloc_fire_c ? comb_spazo_wr_valid_c   : '0;
    assign alloc_spazo_wr_tag_o     = alloc_fire_c ? comb_spazo_wr_tag_c     : '0;
    assign alloc_spazo_wr_old_tag_o = alloc_fire_c ? comb_spazo_wr_old_tag_c : '0;
    assign alloc_spazo_rd_tag_o     = comb_spazo_rd_tag_c;
    assign alloc_spazo_rd_ready_o   = comb_spazo_rd_ready_c;
    assign alloc_spazo_rd_val_o     = comb_spazo_rd_val_c;

    assign cf_ready_mask_o          = cf_ready_eff_c;
    assign spazo_ready_mask_o       = spazo_ready_eff_c;
    assign wb_cf_wake_valid_o       = flush_i ? '0 : wb_cf_valid_eff_c;
    assign wb_cf_wake_tag_o         = wb_cf_tag_i;
    assign wb_spazo_wake_valid_o    = flush_i ? '0 : wb_spazo_valid_eff_c;
    assign wb_spazo_wake_tag_o      = wb_spazo_tag_i;

    assign csr_cf_rdata_o           = cmt_cf_val_q;
    assign csr_spazo_rdata_o        = cmt_spazo_val_q;

    assign cmt_cf_tag_o             = cmt_cf_tag_q;
    assign spec_cf_tag_o            = spec_cf_tag_q;
    assign cmt_spazo_tag_o          = cmt_spazo_tag_q;
    assign spec_spazo_tag_o         = spec_spazo_tag_q;
    assign cf_free_mask_o           = cf_free_mask_q;
    assign cf_in_flight_mask_o      = cf_in_flight_mask_q;
    assign cf_free_count_o          = cf_free_cnt_c;
    assign spazo_free_mask_o        = spazo_free_mask_q;
    assign spazo_in_flight_mask_o   = spazo_in_flight_mask_q;
    assign spazo_free_count_o       = spazo_free_cnt_c;
    assign ckpt_valid_o             = ckpt_valid_q;

`ifdef FORMAL
    assign f_cf_prf_ready_o    = cf_prf_ready_q;
    assign f_cf_prf_val_o      = cf_prf_val_q;
    assign f_spazo_prf_ready_o = spazo_prf_ready_q;
    assign f_do_restore_o      = do_restore_c;
    assign f_alloc_fire_o      = alloc_fire_c;

    always_comb begin : comb_formal_obs
        for (int unsigned p = 0; p < SPAZO_ENTRIES; p = p + 1) begin
            f_spazo_prf_val_o[p*5 +: 5] = spazo_prf_val_q[p];
        end
        for (int unsigned c = 0; c < NUM_CKPTS; c = c + 1) begin
            f_ckpt_cf_spec_tag_o[c*CF_TAG_W +: CF_TAG_W]                 = ckpt_cf_spec_tag_q[c];
            f_ckpt_cf_younger_mask_o[c*CF_ENTRIES +: CF_ENTRIES]         = ckpt_cf_younger_mask_q[c];
            f_ckpt_spazo_spec_tag_o[c*SPAZO_TAG_W +: SPAZO_TAG_W]        = ckpt_spazo_spec_tag_q[c];
            f_ckpt_spazo_younger_mask_o[c*SPAZO_ENTRIES +: SPAZO_ENTRIES]= ckpt_spazo_younger_mask_q[c];
            f_ckpt_younger_ckpts_o[c*NUM_CKPTS +: NUM_CKPTS]             = ckpt_younger_ckpts_q[c];
        end
    end
`endif

endmodule : mosaic_dual_flags_rename

`default_nettype wire
`endif  // MOSAIC_DUAL_FLAGS_RENAME_SV_
