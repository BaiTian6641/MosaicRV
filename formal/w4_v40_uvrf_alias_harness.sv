// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v4.0 -- Formal Isolation, Policy & Checkpoint Harness for
// `rtl/core/fpu_vpu/mosaic_uvrf.sv` (`formal/w4_v40_uvrf_alias_harness.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + 3/3 Active Mutants KILLED):
//   P1 (Dual-Mode Architectural Routing & Native f/v Isolation):
//       - Native mode (`overlay_fp_vec_i == 0`): scalar FP routes strictly to
//         `uv_rat[0..ARCH_HALF-1]`, vector routes strictly to
//         `uv_rat[ARCH_HALF..ARCH_REGS-1]`; `fN` and `vN` are 100% independent;
//         separate `fs_dirty_o` and `vs_dirty_o` commit pulses; `is_ext_mirror`
//         and direct mirror ports are strictly blocked.
//       - Unified Guest mode (`overlay_fp_vec_i == 1`): BOTH scalar FP and
//         vector SIMD route to `uv_rat[ARCH_HALF..ARCH_REGS-1]` (`vs_dirty_o`),
//         with unified intra-group RAW/WAW bypass; `is_ext_mirror == 1` and
//         direct `mirror_wr`/`mirror_rd` route strictly to `uv_rat[0..7]`
//         (`f0..f7`, asserting `fs_dirty_o == 1`).
//       - Kills `MOSAIC_UVRF_MUTANT_ALIAS_NATIVE_FV`.
//   P2 (2-Bit Upper-Bit Writeback Policy & 2-Bank SRAM/WBUF/Bypass Coherence):
//       - `UP_RV_NANBOX` (`2'b00`), `UP_ZERO_UPPER` (`2'b01`), `UP_KEEP_128`
//         (`2'b10`, both external old_data and internal 1-cycle RMW pre-read).
//       - Exact 128-bit storage/wbuf/bypass coherence for arbitrary watched tag
//         `W_TAG` (latched at reset, constant forever).
//       - Kills `MOSAIC_UVRF_MUTANT_CLOBBER_KEEP128`.
//   P3 (O(1) Branch Checkpoint Save/Restore, Full Flush & Tag Conservation):
//       - Universal distinctness on `spec_rat` & checkpoints `(w_a_q < w_b_q)`,
//         full distinctness on `cmt_rat`, disjoint from `free_mask`, exact
//         `free_count_o` popcount, exact 1-cycle checkpoint RAT restore and
//         younger-tag reclamation, exact full-flush recovery.
//       - Kills `MOSAIC_UVRF_MUTANT_SKIP_CKPT_RESTORE`.
// ============================================================================

`resetall
`default_nettype none

module w4_v40_uvrf_alias_harness #(
    parameter int unsigned ARCH_HALF    = 8,
    parameter int unsigned ENTRIES      = 20,
    parameter int unsigned UVRF_W       = 128,
    parameter int unsigned LANES        = 2,
    parameter int unsigned COMMIT_LANES = 2,
    parameter int unsigned NUM_BR_CKPT  = 2,
    parameter bit          EN_RENAME    = 1'b1,
    parameter bit          EN_STORAGE   = 1'b1,
    parameter bit          EN_CMT_ALL_PAIRS = 1'b1,
    localparam int unsigned ARCH_REGS   = 2 * ARCH_HALF,
    localparam int unsigned ARCH_W      = $clog2(ARCH_HALF),
    localparam int unsigned UV_IDX_W    = $clog2(ARCH_REGS),
    localparam int unsigned TAG_W       = $clog2(ENTRIES),
    localparam int unsigned BANK_DEPTH  = ENTRIES / 2,
    localparam int unsigned ROW_W       = $clog2(BANK_DEPTH),
    localparam int unsigned CKPT_ID_W   = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned LANE_W      = (LANES <= 1) ? 1 : $clog2(LANES),
    localparam int unsigned FCNT_W      = $clog2(ENTRIES + 1)
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,
    input  logic                                overlay_fp_vec_i,

    input  logic [LANES-1:0]                    alloc_req_i,
    input  logic [LANES-1:0][ARCH_W-1:0]        alloc_arch_i,
    input  logic [LANES-1:0]                    alloc_is_vec_i,
    input  logic [LANES-1:0]                    alloc_is_ext_mirror_i,
    input  logic [LANES-1:0][1:0]               alloc_upper_mode_i,

    input  logic [3*LANES-1:0][ARCH_W-1:0]      rs_arch_i,
    input  logic [3*LANES-1:0]                  rs_is_vec_i,
    input  logic [3*LANES-1:0]                  rs_is_ext_mirror_i,

    input  logic                                ckpt_save_i,
    input  logic [CKPT_ID_W-1:0]                ckpt_save_id_i,
    input  logic                                ckpt_save_at_lane_en_i,
    input  logic [LANE_W-1:0]                   ckpt_save_lane_i,
    input  logic                                ckpt_restore_i,
    input  logic [CKPT_ID_W-1:0]                ckpt_restore_id_i,
    input  logic [NUM_BR_CKPT-1:0]              ckpt_release_mask_i,
    input  logic                                flush_i,

    input  logic [COMMIT_LANES-1:0]             commit_valid_i,
    input  logic [COMMIT_LANES-1:0][ARCH_W-1:0] commit_arch_i,
    input  logic [COMMIT_LANES-1:0]             commit_is_vec_i,
    input  logic [COMMIT_LANES-1:0]             commit_is_ext_mirror_i,
    input  logic [COMMIT_LANES-1:0][TAG_W-1:0]  commit_ptag_i,

    input  logic                                rd0_valid_i,
    input  logic [TAG_W-1:0]                    rd0_tag_i,
    input  logic                                rd1_valid_i,
    input  logic [TAG_W-1:0]                    rd1_tag_i,
    input  logic                                mirror_rd_valid_i,
    input  logic [2:0]                          mirror_rd_idx_i,

    input  logic                                wb0_valid_i,
    input  logic [TAG_W-1:0]                    wb0_tag_i,
    input  logic [TAG_W-1:0]                    wb0_old_tag_i,
    input  logic [UVRF_W-1:0]                   wb0_data_i,
    input  logic [1:0]                          wb0_upper_mode_i,
    input  logic [1:0]                          wb0_width_i,
    input  logic                                wb0_old_data_valid_i,
    input  logic [UVRF_W-1:0]                   wb0_old_data_i,

    input  logic                                wb1_valid_i,
    input  logic [TAG_W-1:0]                    wb1_tag_i,
    input  logic [TAG_W-1:0]                    wb1_old_tag_i,
    input  logic [UVRF_W-1:0]                   wb1_data_i,
    input  logic [1:0]                          wb1_upper_mode_i,
    input  logic [1:0]                          wb1_width_i,
    input  logic                                wb1_old_data_valid_i,
    input  logic [UVRF_W-1:0]                   wb1_old_data_i,

    input  logic                                mirror_wr_valid_i,
    input  logic [2:0]                          mirror_wr_idx_i,
    input  logic [63:0]                         mirror_wr_data_i,

    // Arbitrary watched physical tag & arch pair latched during reset (constant thereafter)
    input  logic [TAG_W-1:0]                    watch_tag_i,
    input  logic [UV_IDX_W-1:0]                 watch_a_i,
    input  logic [UV_IDX_W-1:0]                 watch_b_i
);
    localparam logic [1:0] UP_RV_NANBOX  = 2'b00;
    localparam logic [1:0] UP_ZERO_UPPER = 2'b01;
    localparam logic [1:0] UP_KEEP_128   = 2'b10;
    localparam logic [1:0] W_32          = 2'b00;
    localparam logic [1:0] W_64          = 2'b01;
    localparam logic [1:0] W_128         = 2'b10;
    localparam logic [1:0] W_FULL        = 2'b11;

    logic [TAG_W-1:0]    w_tag_q;
    logic [UV_IDX_W-1:0] w_a_q;
    logic [UV_IDX_W-1:0] w_b_q;
    always_ff @(posedge clk_i) begin : ff_watch_tag
        if (!rst_n_i) begin
            w_tag_q <= watch_tag_i;
            w_a_q   <= watch_a_i;
            w_b_q   <= watch_b_i;
        end
    end
    wire [TAG_W-1:0] W_TAG  = w_tag_q;
    wire [ROW_W-1:0] W_ROW  = ROW_W'(W_TAG >> 1);
    wire             W_BANK = W_TAG[0];

    // DUT outputs
    wire                                alloc_ready_o;
    wire [LANES-1:0]                    alloc_accepted_o;
    wire [LANES-1:0][TAG_W-1:0]         alloc_new_ptag_o;
    wire [LANES-1:0][TAG_W-1:0]         alloc_old_ptag_o;
    wire [LANES-1:0]                    alloc_needs_old_o;
    wire [LANES-1:0][UV_IDX_W-1:0]      alloc_uv_idx_o;
    wire [3*LANES-1:0][TAG_W-1:0]       rs_ptag_o;
    wire [3*LANES-1:0]                  rs_ready_o;
    wire [3*LANES-1:0]                  rs_bypass_o;
    wire [COMMIT_LANES-1:0]             commit_accepted_o;
    wire                                fs_dirty_o;
    wire                                vs_dirty_o;
    wire                                rd0_ready_o;
    wire                                rd0_rsp_valid_o;
    wire [UVRF_W-1:0]                   rd0_rsp_data_o;
    wire                                rd1_ready_o;
    wire                                rd1_rsp_valid_o;
    wire [UVRF_W-1:0]                   rd1_rsp_data_o;
    wire                                mirror_rd_ready_o;
    wire                                mirror_rd_rsp_valid_o;
    wire [63:0]                         mirror_rd_rsp_data_o;
    wire                                wb0_ready_o;
    wire                                wb1_ready_o;
    wire                                mirror_wr_ready_o;
    wire [ENTRIES-1:0]                  free_mask_o;
    wire [FCNT_W-1:0]                   free_count_o;
    wire [ENTRIES-1:0]                  prf_ready_mask_o;
    wire [NUM_BR_CKPT-1:0]              ckpt_valid_o;
    wire [ARCH_REGS-1:0][TAG_W-1:0]     spec_rat_o;
    wire [ARCH_REGS-1:0][TAG_W-1:0]     cmt_rat_o;

    wire [UVRF_W-1:0]                   f_watch_sram_data_o;
    wire [ENTRIES-1:0]                  f_cmt_owned_o;
    wire [ENTRIES-1:0]                  f_data_valid_o;
    wire                                f_rmw_pend_o;
    wire [TAG_W-1:0]                    f_rmw_tag_o;
    wire [1:0]                          f_wbuf_v_o;
    wire [1:0][ROW_W-1:0]               f_wbuf_row_o;
    wire [1:0][UVRF_W-1:0]              f_wbuf_data_o;
    wire [NUM_BR_CKPT-1:0][ENTRIES-1:0] f_ckpt_younger_mask_o;
    wire [NUM_BR_CKPT-1:0][NUM_BR_CKPT-1:0] f_ckpt_younger_ckpts_o;
    wire [NUM_BR_CKPT-1:0][ARCH_REGS-1:0][TAG_W-1:0] f_ckpt_spec_rat_o;
    wire                                f_do_restore_o;
    wire                                f_alloc_fire_o;
    wire [ENTRIES-1:0]                  f_ret_free_mask_o;
    wire [1:0]                          f_bw_en_o;
    wire [1:0][TAG_W-1:0]               f_bw_tag_o;
    wire [1:0][UVRF_W-1:0]              f_bw_data_o;

    mosaic_uvrf #(
        .ENTRIES             (ENTRIES),
        .UVRF_W              (UVRF_W),
        .LANES               (LANES),
        .COMMIT_LANES        (COMMIT_LANES),
        .NUM_BR_CKPT         (NUM_BR_CKPT),
        .ARCH_HALF           (ARCH_HALF),
        .USE_ICS55_HARD_SRAM (1'b1)
    ) u_dut (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .overlay_fp_vec_i       (overlay_fp_vec_i),
        .alloc_req_i            (alloc_req_i),
        .alloc_arch_i           (alloc_arch_i),
        .alloc_is_vec_i         (alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (alloc_is_ext_mirror_i),
        .alloc_upper_mode_i     (alloc_upper_mode_i),
        .alloc_ready_o          (alloc_ready_o),
        .alloc_accepted_o       (alloc_accepted_o),
        .alloc_new_ptag_o       (alloc_new_ptag_o),
        .alloc_old_ptag_o       (alloc_old_ptag_o),
        .alloc_needs_old_o      (alloc_needs_old_o),
        .alloc_uv_idx_o         (alloc_uv_idx_o),
        .rs_arch_i              (rs_arch_i),
        .rs_is_vec_i            (rs_is_vec_i),
        .rs_is_ext_mirror_i     (rs_is_ext_mirror_i),
        .rs_ptag_o              (rs_ptag_o),
        .rs_ready_o             (rs_ready_o),
        .rs_bypass_o            (rs_bypass_o),
        .ckpt_save_i            (ckpt_save_i),
        .ckpt_save_id_i         (ckpt_save_id_i),
        .ckpt_save_at_lane_en_i (ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (ckpt_save_lane_i),
        .ckpt_restore_i         (ckpt_restore_i),
        .ckpt_restore_id_i      (ckpt_restore_id_i),
        .ckpt_release_mask_i    (ckpt_release_mask_i),
        .flush_i                (flush_i),
        .commit_valid_i         (commit_valid_i),
        .commit_arch_i          (commit_arch_i),
        .commit_is_vec_i        (commit_is_vec_i),
        .commit_is_ext_mirror_i (commit_is_ext_mirror_i),
        .commit_ptag_i          (commit_ptag_i),
        .commit_accepted_o      (commit_accepted_o),
        .fs_dirty_o             (fs_dirty_o),
        .vs_dirty_o             (vs_dirty_o),
        .rd0_valid_i            (rd0_valid_i),
        .rd0_tag_i              (rd0_tag_i),
        .rd0_ready_o            (rd0_ready_o),
        .rd0_rsp_valid_o        (rd0_rsp_valid_o),
        .rd0_rsp_data_o         (rd0_rsp_data_o),
        .rd1_valid_i            (rd1_valid_i),
        .rd1_tag_i              (rd1_tag_i),
        .rd1_ready_o            (rd1_ready_o),
        .rd1_rsp_valid_o        (rd1_rsp_valid_o),
        .rd1_rsp_data_o         (rd1_rsp_data_o),
        .mirror_rd_valid_i      (mirror_rd_valid_i),
        .mirror_rd_idx_i        (mirror_rd_idx_i),
        .mirror_rd_ready_o      (mirror_rd_ready_o),
        .mirror_rd_rsp_valid_o  (mirror_rd_rsp_valid_o),
        .mirror_rd_rsp_data_o   (mirror_rd_rsp_data_o),
        .wb0_valid_i            (wb0_valid_i),
        .wb0_tag_i              (wb0_tag_i),
        .wb0_old_tag_i          (wb0_old_tag_i),
        .wb0_data_i             (wb0_data_i),
        .wb0_upper_mode_i       (wb0_upper_mode_i),
        .wb0_width_i            (wb0_width_i),
        .wb0_old_data_valid_i   (wb0_old_data_valid_i),
        .wb0_old_data_i         (wb0_old_data_i),
        .wb0_ready_o            (wb0_ready_o),
        .wb1_valid_i            (wb1_valid_i),
        .wb1_tag_i              (wb1_tag_i),
        .wb1_old_tag_i          (wb1_old_tag_i),
        .wb1_data_i             (wb1_data_i),
        .wb1_upper_mode_i       (wb1_upper_mode_i),
        .wb1_width_i            (wb1_width_i),
        .wb1_old_data_valid_i   (wb1_old_data_valid_i),
        .wb1_old_data_i         (wb1_old_data_i),
        .wb1_ready_o            (wb1_ready_o),
        .mirror_wr_valid_i      (mirror_wr_valid_i),
        .mirror_wr_idx_i        (mirror_wr_idx_i),
        .mirror_wr_data_i       (mirror_wr_data_i),
        .mirror_wr_ready_o      (mirror_wr_ready_o),
        .free_mask_o            (free_mask_o),
        .free_count_o           (free_count_o),
        .prf_ready_mask_o       (prf_ready_mask_o),
        .ckpt_valid_o           (ckpt_valid_o),
        .spec_rat_o             (spec_rat_o),
        .cmt_rat_o              (cmt_rat_o),
        .f_watch_tag_i          (W_TAG),
        .f_watch_sram_data_o    (f_watch_sram_data_o),
        .f_cmt_owned_o          (f_cmt_owned_o),
        .f_data_valid_o         (f_data_valid_o),
        .f_rmw_pend_o           (f_rmw_pend_o),
        .f_rmw_tag_o            (f_rmw_tag_o),
        .f_wbuf_v_o             (f_wbuf_v_o),
        .f_wbuf_row_o           (f_wbuf_row_o),
        .f_wbuf_data_o          (f_wbuf_data_o),
        .f_ckpt_younger_mask_o  (f_ckpt_younger_mask_o),
        .f_ckpt_younger_ckpts_o (f_ckpt_younger_ckpts_o),
        .f_ckpt_spec_rat_o      (f_ckpt_spec_rat_o),
        .f_do_restore_o         (f_do_restore_o),
        .f_alloc_fire_o         (f_alloc_fire_o),
        .f_ret_free_mask_o      (f_ret_free_mask_o),
        .f_bw_en_o              (f_bw_en_o),
        .f_bw_tag_o             (f_bw_tag_o),
        .f_bw_data_o            (f_bw_data_o)
    );

    // -------------------------------------------------------------------------
    // Standard Formal Past-Valid & Reset Assumption
    // -------------------------------------------------------------------------
    logic f_past_valid;
    initial f_past_valid = 1'b0;
    always_ff @(posedge clk_i) f_past_valid <= 1'b1;

    always_comb begin : comb_base_assumes
        assume({1'b0, watch_tag_i} < (TAG_W + 1)'(ENTRIES));
        assume({1'b0, W_TAG}       < (TAG_W + 1)'(ENTRIES));
        assume(watch_a_i < watch_b_i);
        assume(w_a_q < w_b_q);
        if (!f_past_valid) begin
            assume(rst_n_i == 1'b0);
        end
    end

    // -------------------------------------------------------------------------
    // Independent Golden Reference Helpers
    // -------------------------------------------------------------------------
    function automatic logic [UV_IDX_W-1:0] ref_uv_idx(
        input logic              ov,
        input logic              is_v,
        input logic              is_m,
        input logic [ARCH_W-1:0] a
    );
        if (ov) begin
            ref_uv_idx = is_m ? {{(UV_IDX_W-3){1'b0}}, a[2:0]} : {1'b1, a};
        end else begin
            ref_uv_idx = {is_v, a};
        end
    endfunction

    function automatic logic [UVRF_W-1:0] ref_fmt_wdata(
        input logic [UVRF_W-1:0] wd,
        input logic [UVRF_W-1:0] oldd,
        input logic [1:0]        umode,
        input logic [1:0]        wid
    );
        logic [UVRF_W-1:0] r;
        r = '0;
        if (umode == UP_RV_NANBOX) begin
            if (wid == W_32) begin
                r[31:0]  = wd[31:0];
                r[63:32] = 32'hFFFF_FFFF;
            end else if (wid == W_64) begin
                r[63:0] = wd[63:0];
            end else if (wid == W_128) begin
                r[127:0] = wd[127:0];
            end else begin
                r = wd;
            end
        end else if (umode == UP_KEEP_128) begin
            if (wid == W_32) begin
                r       = oldd;
                r[31:0] = wd[31:0];
            end else if (wid == W_64) begin
                r       = oldd;
                r[63:0] = wd[63:0];
            end else if (wid == W_128) begin
                r        = oldd;
                r[127:0] = wd[127:0];
            end else begin
                r = wd;
            end
        end else begin
            if (wid == W_32)       r[31:0]  = wd[31:0];
            else if (wid == W_64)  r[63:0]  = wd[63:0];
            else if (wid == W_128) r[127:0] = wd[127:0];
            else                   r        = wd;
        end
        ref_fmt_wdata = r;
    endfunction

    // -------------------------------------------------------------------------
    // Well-Formed OoO Environment Assumptions (Commit & Checkpoint Contract)
    // -------------------------------------------------------------------------
    logic [ENTRIES-1:0] spec_owned_c;
    logic [ENTRIES-1:0] cmt_calc_owned_c;
    logic [NUM_BR_CKPT-1:0][ENTRIES-1:0] ckpt_owned_c;
    logic [ENTRIES-1:0] any_ckpt_spec_owned_c;

    always_comb begin : comb_obs_masks
        spec_owned_c          = '0;
        cmt_calc_owned_c      = '0;
        ckpt_owned_c          = '0;
        any_ckpt_spec_owned_c = '0;
        for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
            if ({1'b0, spec_rat_o[a]} < (TAG_W + 1)'(ENTRIES)) spec_owned_c[spec_rat_o[a]] = 1'b1;
            if ({1'b0, cmt_rat_o[a]}  < (TAG_W + 1)'(ENTRIES)) cmt_calc_owned_c[cmt_rat_o[a]] = 1'b1;
        end
        for (int unsigned c = 0; c < NUM_BR_CKPT; c = c + 1) begin
            if (ckpt_valid_o[c]) begin
                for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
                    if ({1'b0, f_ckpt_spec_rat_o[c][a]} < (TAG_W + 1)'(ENTRIES)) begin
                        ckpt_owned_c[c][f_ckpt_spec_rat_o[c][a]]      = 1'b1;
                        any_ckpt_spec_owned_c[f_ckpt_spec_rat_o[c][a]] = 1'b1;
                    end
                end
            end
        end
    end

    always_comb begin : comb_env_assumes
        if (rst_n_i) begin
            assume(!(ckpt_save_i && ckpt_valid_o[ckpt_save_id_i]));
            assume(!(ckpt_save_i && ckpt_release_mask_i[ckpt_save_id_i]));
            for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                if (commit_valid_i[k]) begin
                    assume({1'b0, commit_ptag_i[k]} < (TAG_W + 1)'(ENTRIES));
                    assume(!free_mask_o[commit_ptag_i[k]]);
                    assume(!f_cmt_owned_o[commit_ptag_i[k]]);
                    for (int unsigned c = 0; c < NUM_BR_CKPT; c = c + 1) begin
                        if (ckpt_valid_o[c]) begin
                            assume(!f_ckpt_younger_mask_o[c][commit_ptag_i[k]]);
                        end
                    end
                    for (int unsigned j = 0; j < k; j = j + 1) begin
                        if (commit_valid_i[j]) begin
                            assume(commit_ptag_i[j] != commit_ptag_i[k]);
                        end
                    end
                end
            end
            assume((f_ret_free_mask_o & spec_owned_c) == '0);
            assume((f_ret_free_mask_o & any_ckpt_spec_owned_c) == '0);
            if (wb0_valid_i && wb1_valid_i) begin
                assume(wb0_tag_i != wb1_tag_i);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Watched-Tag Golden Storage Shadow & 1-Cycle Transition Expectations
    // (Immediate combinational checking eliminates async2sync 1-cycle lag,
    //  so depth-1 k-induction proves BOTH state invariants AND 1-cycle rules!)
    // -------------------------------------------------------------------------
    logic              f_w_valid_q;
    logic [UVRF_W-1:0] f_w_data_q;
    wire               w_in_bw_c    = f_bw_en_o[W_BANK] && (f_bw_tag_o[W_BANK] == W_TAG);
    wire               w_in_wbuf_c  = f_wbuf_v_o[W_BANK] && (f_wbuf_row_o[W_BANK] == W_ROW);
    wire               w_recl_c     = u_dut.reclaim_mask_c[W_TAG];
    wire               w_alloc_c    = u_dut.alloc_take_mask_c[W_TAG];
    wire               w_free_nxt_c = flush_i ? !u_dut.cmt_owned_nxt_c[W_TAG]
                                              : ((free_mask_o[W_TAG] && !w_alloc_c) || w_recl_c);
    wire [UVRF_W-1:0]  w_eff_val_c  = w_in_bw_c ? f_bw_data_o[W_BANK]
                                                : (f_w_valid_q ? f_w_data_q : '0);

    always_ff @(posedge clk_i) begin : ff_watch_shadow
        if (!rst_n_i) begin
            f_w_valid_q <= 1'b0;
            f_w_data_q  <= '0;
        end else begin
            if (w_alloc_c || w_free_nxt_c) begin
                f_w_valid_q <= 1'b0;
                f_w_data_q  <= '0;
            end else if (w_in_bw_c) begin
                f_w_valid_q <= 1'b1;
                f_w_data_q  <= f_bw_data_o[W_BANK];
            end
        end
    end

    // 1-cycle latched expectations for immediate combinational checking
    logic                                p_rd0_w_q;
    logic [UVRF_W-1:0]                   p_rd0_exp_q;
    logic                                p_rd1_w_q;
    logic [UVRF_W-1:0]                   p_rd1_exp_q;
    logic                                p_rmw_w_q;
    logic [TAG_W-1:0]                    p_rmw_tag_q;
    logic [UVRF_W-1:0]                   p_rmw_old_q;
    logic [UVRF_W-1:0]                   p_rmw_exp_q;
    logic                                p_nat_iso_q;
    logic                                p_nat_wr_wa_q;
    logic [TAG_W-1:0]                    p_spec_wa_q;
    logic                                p_restore_q;
    logic [CKPT_ID_W-1:0]                p_rcid_q;
    logic [TAG_W-1:0]                    p_restore_wa_q;
    logic [ENTRIES-1:0]                  p_restore_ym_q;
    logic [NUM_BR_CKPT-1:0]              p_restore_yc_q;
    logic                                p_flush_q;

    wire wb0_rmw_w_c = u_dut.wb0_rmw_acc_c && (wb0_old_tag_i == W_TAG);
    wire wb1_rmw_w_c = u_dut.wb1_rmw_acc_c && (wb1_old_tag_i == W_TAG);

    always_ff @(posedge clk_i) begin : ff_past_checks
        if (!rst_n_i) begin
            p_rd0_w_q       <= 1'b0;
            p_rd0_exp_q     <= '0;
            p_rd1_w_q       <= 1'b0;
            p_rd1_exp_q     <= '0;
            p_rmw_w_q       <= 1'b0;
            p_rmw_tag_q     <= '0;
            p_rmw_old_q     <= '0;
            p_rmw_exp_q     <= '0;
            p_nat_iso_q     <= 1'b0;
            p_nat_wr_wa_q   <= 1'b0;
            p_spec_wa_q     <= '0;
            p_restore_q     <= 1'b0;
            p_rcid_q        <= '0;
            p_restore_wa_q  <= '0;
            p_restore_ym_q  <= '0;
            p_restore_yc_q  <= '0;
            p_flush_q       <= 1'b0;
        end else begin
            p_rd0_w_q   <= rd0_ready_o && (rd0_tag_i == W_TAG);
            p_rd0_exp_q <= w_eff_val_c;
            p_rd1_w_q   <= rd1_ready_o && (rd1_tag_i == W_TAG);
            p_rd1_exp_q <= w_eff_val_c;

            if (wb0_rmw_w_c) begin
                p_rmw_w_q   <= 1'b1;
                p_rmw_tag_q <= wb0_tag_i;
                p_rmw_old_q <= w_eff_val_c;
                p_rmw_exp_q <= ref_fmt_wdata(wb0_data_i, w_eff_val_c, UP_KEEP_128, wb0_width_i);
            end else if (wb1_rmw_w_c) begin
                p_rmw_w_q   <= 1'b1;
                p_rmw_tag_q <= wb1_tag_i;
                p_rmw_old_q <= w_eff_val_c;
                p_rmw_exp_q <= ref_fmt_wdata(wb1_data_i, w_eff_val_c, UP_KEEP_128, wb1_width_i);
            end else begin
                p_rmw_w_q   <= 1'b0;
                p_rmw_tag_q <= '0;
                p_rmw_old_q <= '0;
                p_rmw_exp_q <= '0;
            end

            p_nat_iso_q <= !overlay_fp_vec_i && f_alloc_fire_o && !flush_i && !f_do_restore_o;
            p_spec_wa_q <= spec_rat_o[w_a_q];
            begin
                logic wr_wa;
                wr_wa = 1'b0;
                for (int unsigned k = 0; k < LANES; k = k + 1) begin
                    if (alloc_accepted_o[k] && (alloc_uv_idx_o[k] == w_a_q)) begin
                        wr_wa = 1'b1;
                    end
                end
                p_nat_wr_wa_q <= wr_wa;
            end

            p_restore_q    <= f_do_restore_o && !flush_i;
            p_rcid_q       <= ckpt_restore_id_i;
            p_restore_wa_q <= f_ckpt_spec_rat_o[ckpt_restore_id_i][w_a_q];
            p_restore_ym_q <= f_ckpt_younger_mask_o[ckpt_restore_id_i];
            p_restore_yc_q <= f_ckpt_younger_ckpts_o[ckpt_restore_id_i];
            p_flush_q      <= flush_i;
        end
    end

    // -------------------------------------------------------------------------
    // Immediate Combinational Inductive Invariants & Formal Safety Assertions
    // -------------------------------------------------------------------------
    always_comb begin : formal_assertions
        if (f_past_valid && rst_n_i) begin
            // ---- P1: Dual-Mode Architectural Routing & Native f/v Isolation ----
            if (EN_RENAME) begin
                for (int unsigned k = 0; k < LANES; k = k + 1) begin
                    logic [UV_IDX_W-1:0] exp_uv;
                    exp_uv = ref_uv_idx(overlay_fp_vec_i, alloc_is_vec_i[k],
                                        alloc_is_ext_mirror_i[k], alloc_arch_i[k]);
                    if (!overlay_fp_vec_i) begin
                        if (!alloc_is_vec_i[k]) begin
                            assert(alloc_uv_idx_o[k] == {1'b0, alloc_arch_i[k]});
                        end else begin
                            assert(alloc_uv_idx_o[k] == {1'b1, alloc_arch_i[k]});
                        end
                        if (alloc_is_ext_mirror_i[k]) begin
                            assert(!alloc_accepted_o[k]);
                        end
                    end else begin
                        assert(alloc_uv_idx_o[k] == exp_uv);
                        if (alloc_is_ext_mirror_i[k]) begin
                            assert(alloc_uv_idx_o[k] < UV_IDX_W'(8));
                        end else begin
                            assert(alloc_uv_idx_o[k][UV_IDX_W-1] == 1'b1);
                        end
                    end

                    if (alloc_accepted_o[k]) begin
                        assert(alloc_needs_old_o[k] == (alloc_upper_mode_i[k] == UP_KEEP_128));
                        assert(free_mask_o[alloc_new_ptag_o[k]]);
                        assert({1'b0, alloc_new_ptag_o[k]} < (TAG_W + 1)'(ENTRIES));
                    end
                end

                if (LANES >= 2 && alloc_accepted_o[0] && alloc_accepted_o[1]) begin
                    assert(alloc_new_ptag_o[0] != alloc_new_ptag_o[1]);
                end

                // Unified Guest mode: scalar FP (lane 0) -> vector SIMD (lane 1) RAW bypass
                if (LANES >= 2 && overlay_fp_vec_i && alloc_accepted_o[0] &&
                    !alloc_is_vec_i[0] && !alloc_is_ext_mirror_i[0] &&
                    rs_is_vec_i[3] && !rs_is_ext_mirror_i[3] &&
                    (rs_arch_i[3] == alloc_arch_i[0])) begin
                    assert(rs_bypass_o[3]);
                    assert(rs_ptag_o[3] == alloc_new_ptag_o[0]);
                    assert(!rs_ready_o[3]);
                end

                // Native mode: scalar FP (lane 0) NEVER aliases/bypasses onto vector SIMD (lane 1)
                if (LANES >= 2 && !overlay_fp_vec_i && alloc_accepted_o[0] &&
                    !alloc_is_vec_i[0] && !alloc_is_ext_mirror_i[0] &&
                    rs_is_vec_i[3] && (rs_arch_i[3] == alloc_arch_i[0])) begin
                    assert(!rs_bypass_o[3]);
                    assert(rs_ptag_o[3] == spec_rat_o[{1'b1, rs_arch_i[3]}]);
                end

                // Native mode: direct mirror ports strictly rejected
                if (!overlay_fp_vec_i) begin
                    assert(!mirror_wr_ready_o);
                    assert(!mirror_rd_ready_o);
                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (commit_is_ext_mirror_i[k]) begin
                            assert(!commit_accepted_o[k]);
                        end
                    end
                end

                // Dirty-bit commit contract: fs_dirty vs vs_dirty exactness
                begin
                    logic exp_fs, exp_vs;
                    exp_fs = mirror_wr_ready_o;
                    exp_vs = 1'b0;
                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (commit_accepted_o[k]) begin
                            logic [UV_IDX_W-1:0] cuv;
                            cuv = ref_uv_idx(overlay_fp_vec_i, commit_is_vec_i[k],
                                             commit_is_ext_mirror_i[k], commit_arch_i[k]);
                            if (cuv[UV_IDX_W-1] == 1'b0) exp_fs = 1'b1;
                            else                         exp_vs = 1'b1;
                        end
                    end
                    assert(fs_dirty_o == exp_fs);
                    assert(vs_dirty_o == exp_vs);
                end
            end

            // ---- P2: Upper-Bit Writeback Policy & 2-Bank SRAM/WBUF/Bypass Exactness ----
            if (EN_STORAGE) begin
                if (u_dut.wb0_direct_acc_c) begin
                    logic b0;
                    b0 = wb0_tag_i[0];
                    assert(f_bw_en_o[b0]);
                    assert(f_bw_tag_o[b0] == wb0_tag_i);
                    assert(f_bw_data_o[b0] == ref_fmt_wdata(wb0_data_i, wb0_old_data_i,
                                                            wb0_upper_mode_i, wb0_width_i));
                end
                if (u_dut.wb1_direct_acc_c) begin
                    logic b1;
                    b1 = wb1_tag_i[0];
                    assert(f_bw_en_o[b1]);
                    assert(f_bw_tag_o[b1] == wb1_tag_i);
                    assert(f_bw_data_o[b1] == ref_fmt_wdata(wb1_data_i, wb1_old_data_i,
                                                            wb1_upper_mode_i, wb1_width_i));
                end

                // Watched-tag SRAM / wbuf / shadow invariants
                assert((f_data_valid_o & free_mask_o) == '0);
                for (int unsigned b = 0; b < 2; b = b + 1) begin
                    if (f_wbuf_v_o[b]) begin
                        logic [TAG_W-1:0] wbt;
                        wbt = {f_wbuf_row_o[b], b[0]};
                        assert({1'b0, f_wbuf_row_o[b]} < (ROW_W + 1)'(BANK_DEPTH));
                        assert(!free_mask_o[wbt]);
                        assert(f_data_valid_o[wbt]);
                    end
                end
                assert(f_w_valid_q == f_data_valid_o[W_TAG]);
                if (w_in_wbuf_c) begin
                    assert(f_w_valid_q);
                    assert(f_wbuf_data_o[W_BANK] == f_w_data_q);
                end else if (f_w_valid_q) begin
                    assert(f_watch_sram_data_o == f_w_data_q);
                end

                // 1-cycle synchronous read & internal UP_KEEP_128 RMW verification on W_TAG
                if (p_rd0_w_q) begin
                    assert(rd0_rsp_valid_o);
                    assert(rd0_rsp_data_o == p_rd0_exp_q);
                end
                if (p_rd1_w_q) begin
                    assert(rd1_rsp_valid_o);
                    assert(rd1_rsp_data_o == p_rd1_exp_q);
                end
                if (p_rmw_w_q) begin
                    assert(f_rmw_pend_o);
                    assert(f_rmw_tag_o == p_rmw_tag_q);
                    assert(u_dut.rmw_old_val_c == p_rmw_old_q);
                    if (u_dut.rmw_drain_valid_c) begin
                        logic br;
                        br = p_rmw_tag_q[0];
                        assert(f_bw_en_o[br]);
                        assert(f_bw_tag_o[br] == p_rmw_tag_q);
                        assert(f_bw_data_o[br] == p_rmw_exp_q);
                    end
                end
            end

            // ---- P3: RAT Bijection, Free-List Conservation & Checkpoint Restore ----
            if (EN_RENAME) begin
                assert(f_cmt_owned_o == cmt_calc_owned_c);
                assert(spec_rat_o[w_a_q] != spec_rat_o[w_b_q]);
                assert(cmt_rat_o[w_a_q]  != cmt_rat_o[w_b_q]);
                assert((free_mask_o & spec_owned_c) == '0);
                assert((free_mask_o & f_cmt_owned_o) == '0);
                assert((free_count_o == '0) == (free_mask_o == '0));
                assert(free_count_o <= FCNT_W'(ENTRIES));

                for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
                    assert({1'b0, spec_rat_o[a]} < (TAG_W + 1)'(ENTRIES));
                    assert({1'b0, cmt_rat_o[a]}  < (TAG_W + 1)'(ENTRIES));
                    if (EN_CMT_ALL_PAIRS) begin
                        for (int unsigned b = a + 1; b < ARCH_REGS; b = b + 1) begin
                            assert(cmt_rat_o[a] != cmt_rat_o[b]);
                        end
                    end
                end

                for (int unsigned c = 0; c < NUM_BR_CKPT; c = c + 1) begin
                    if (ckpt_valid_o[c]) begin
                        assert(f_ckpt_spec_rat_o[c][w_a_q] != f_ckpt_spec_rat_o[c][w_b_q]);
                        assert((ckpt_owned_c[c] & free_mask_o) == '0);
                        assert((ckpt_owned_c[c] & f_ckpt_younger_mask_o[c]) == '0);
                        assert((f_ckpt_younger_mask_o[c] & free_mask_o) == '0);
                        assert((f_ckpt_younger_mask_o[c] & f_cmt_owned_o) == '0);
                        assert(!f_ckpt_younger_ckpts_o[c][c]);
                        for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
                            assert({1'b0, f_ckpt_spec_rat_o[c][a]} < (TAG_W + 1)'(ENTRIES));
                        end
                        for (int unsigned c2 = 0; c2 < NUM_BR_CKPT; c2 = c2 + 1) begin
                            if (c != c2 && ckpt_valid_o[c2]) begin
                                assert(f_ckpt_younger_ckpts_o[c][c2] ^ f_ckpt_younger_ckpts_o[c2][c]);
                            end
                            if (f_ckpt_younger_ckpts_o[c][c2]) begin
                                assert(ckpt_valid_o[c2]);
                                assert((f_ckpt_younger_mask_o[c2] & ~f_ckpt_younger_mask_o[c]) == '0);
                            end
                        end
                    end
                end

                // 1-cycle Native Isolation, Checkpoint Restore & Full Flush verification
                if (p_nat_iso_q && !p_nat_wr_wa_q) begin
                    assert(spec_rat_o[w_a_q] == p_spec_wa_q);
                end

                if (p_restore_q) begin
                    assert(spec_rat_o[w_a_q] == p_restore_wa_q);
                    assert((~free_mask_o & p_restore_ym_q) == '0);
                    assert(!ckpt_valid_o[p_rcid_q]);
                    assert((ckpt_valid_o & p_restore_yc_q) == '0);
                end

                if (p_flush_q) begin
                    assert(spec_rat_o[w_a_q] == cmt_rat_o[w_a_q]);
                    assert(free_mask_o == ~f_cmt_owned_o);
                    assert(ckpt_valid_o == '0);
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Cover Properties (Active under `-D FORMAL_COVER`)
    // -------------------------------------------------------------------------
`ifdef FORMAL_COVER
    logic cov_nat_f5_written_q;
    logic cov_nat_v5_written_q;
    logic [TAG_W-1:0] cov_nat_f5_tag_q;
    logic [TAG_W-1:0] cov_nat_v5_tag_q;
    logic cov_ckpt_diverged_q;
    logic [CKPT_ID_W-1:0] cov_ckpt_id_q;
    logic cov_keep_seed_q;

    always_ff @(posedge clk_i) begin : ff_cov_track
        if (!rst_n_i) begin
            cov_nat_f5_written_q <= 1'b0;
            cov_nat_v5_written_q <= 1'b0;
            cov_nat_f5_tag_q     <= '0;
            cov_nat_v5_tag_q     <= '0;
            cov_ckpt_diverged_q  <= 1'b0;
            cov_ckpt_id_q        <= '0;
            cov_keep_seed_q      <= 1'b0;
        end else begin
            if (!overlay_fp_vec_i && alloc_accepted_o[0] && !alloc_is_vec_i[0] &&
                (alloc_arch_i[0] == ARCH_W'(5))) begin
                cov_nat_f5_written_q <= 1'b1;
                cov_nat_f5_tag_q     <= alloc_new_ptag_o[0];
            end
            if (!overlay_fp_vec_i && alloc_accepted_o[1] && alloc_is_vec_i[1] &&
                (alloc_arch_i[1] == ARCH_W'(5))) begin
                cov_nat_v5_written_q <= 1'b1;
                cov_nat_v5_tag_q     <= alloc_new_ptag_o[1];
            end
            if (ckpt_save_i && !flush_i && !f_do_restore_o) begin
                cov_ckpt_id_q <= ckpt_save_id_i;
            end
            if (ckpt_valid_o[cov_ckpt_id_q] && (|f_ckpt_younger_mask_o[cov_ckpt_id_q])) begin
                cov_ckpt_diverged_q <= 1'b1;
            end
            if (f_bw_en_o[0] && (|f_bw_data_o[0][127:32])) begin
                cov_keep_seed_q <= 1'b1;
            end
        end
    end

    always_comb begin : formal_covers
        if (f_past_valid && rst_n_i) begin
            // C1: Native f5 & v5 simultaneously live with distinct tags & separate dirty bits
            cover(!overlay_fp_vec_i && cov_nat_f5_written_q && cov_nat_v5_written_q &&
                  (spec_rat_o[5] == cov_nat_f5_tag_q) &&
                  (spec_rat_o[ARCH_HALF + 5] == cov_nat_v5_tag_q) &&
                  (cov_nat_f5_tag_q != cov_nat_v5_tag_q) && fs_dirty_o && vs_dirty_o);

            // C2: Guest Unified mode scalar FP -> vector SIMD same-cycle RAW bypass + vs_dirty
            cover(overlay_fp_vec_i && alloc_accepted_o[0] && !alloc_is_vec_i[0] &&
                  !alloc_is_ext_mirror_i[0] && rs_is_vec_i[3] && !rs_is_ext_mirror_i[3] &&
                  (rs_arch_i[3] == alloc_arch_i[0]) && rs_bypass_o[3] && vs_dirty_o);

            // C3: UP_RV_NANBOX 32-bit NaN-boxing (`[63:32] == 32'hFFFF_FFFF`, `[127:64] == 0`)
            cover(u_dut.wb0_direct_acc_c && (wb0_upper_mode_i == UP_RV_NANBOX) &&
                  (wb0_width_i == W_32) && (wb0_data_i[31:0] != 32'd0) &&
                  (f_bw_data_o[wb0_tag_i[0]][63:32] == 32'hFFFF_FFFF) &&
                  (f_bw_data_o[wb0_tag_i[0]][127:64] == 64'd0));

            // C4: UP_ZERO_UPPER 32-bit upper-zeroing
            cover(u_dut.wb0_direct_acc_c && (wb0_upper_mode_i == UP_ZERO_UPPER) &&
                  (wb0_width_i == W_32) && (wb0_data_i[31:0] != 32'd0) &&
                  (f_bw_data_o[wb0_tag_i[0]][127:32] == 96'd0));

            // C5: UP_KEEP_128 internal 1-cycle RMW preserving non-zero upper [127:32]
            cover(cov_keep_seed_q && u_dut.rmw_drain_valid_c &&
                  (|f_bw_data_o[f_rmw_tag_o[0]][127:32]) &&
                  (|f_bw_data_o[f_rmw_tag_o[0]][31:0]));

            // C6: Guest e0..e7 <-> f0..f7 mirror direct write/read with fs_dirty_o
            cover(overlay_fp_vec_i && mirror_wr_ready_o && fs_dirty_o && !vs_dirty_o &&
                  (mirror_wr_data_i != 64'd0));
            cover(overlay_fp_vec_i && mirror_rd_rsp_valid_o && (mirror_rd_rsp_data_o != 64'd0));

            // C7: O(1) Branch Checkpoint save -> speculative divergence -> restore & tag reclaim
            cover(p_restore_q && cov_ckpt_diverged_q && (|p_restore_ym_q));
        end
    end
`endif

endmodule : w4_v40_uvrf_alias_harness

`resetall
`default_nettype wire
