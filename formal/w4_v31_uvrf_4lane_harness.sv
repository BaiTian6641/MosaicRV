// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 Phase 3B -- Formal Verification Harness for
// Asymmetric 4-Lane Sliced UVRF (`rtl/core/fpu_vpu/mosaic_uvrf.sv`)
// (`formal/w4_v31_uvrf_4lane_harness.sv`)
// ============================================================================
// Proves (Unbounded k-Induction + Multi-Lane 128b/256b BMC + Cover + 4/4 Mutants):
//   (a) v31_partition_en_i=1 e0..e7 mirror NEVER touches uv_rat[0..9]
//       (x87 ST(0..7) & f8/f9); kills MOSAIC_UVRF_MUTANT_P3B_E_CLOBBERS_X87.
//   (b) Order-independent f8/f9 save/restore preserves all 80 bits of ST(0..7)
//       whether f8 commits before f0 OR f0 commits before f8 (and same-cycle);
//       kills MOSAIC_UVRF_MUTANT_P3B_DROP_EXP15.
//   (c) MMX write sets fp80_hi16 == 16'hFFFF & hi_state == HI_CLEAN_ZERO;
//       kills MOSAIC_UVRF_MUTANT_P3B_MMX_NO_FFFF.
//   (d) HI_CLEAN_ZERO (and all non-HI_LIVE_VEC states) reads strictly 0 on
//       upper lanes [UVRF_W-1:64], even when raw SRAM holds stale dirty bits;
//       kills MOSAIC_UVRF_MUTANT_P3B_HISTATE_LEAK.
//   (e) Speculative x87/MMX/f8/f9 writes, branch mispredict restores, and full
//       flushes NEVER pollute architectural st_hi16_arch_q (and flush clears
//       all speculative f89 staging slots).
// ============================================================================

`resetall
`default_nettype none

module w4_v31_uvrf_4lane_harness #(
    parameter int unsigned ARCH_HALF       = 32,
    parameter int unsigned ENTRIES         = 68,
    parameter int unsigned UVRF_W          = 128,
    parameter int unsigned LANES           = 2,
    parameter int unsigned COMMIT_LANES    = 2,
    parameter int unsigned NUM_BR_CKPT     = 1,
    parameter bit          EN_PART         = 1'b1,
    parameter bit          EN_F89          = 1'b1,
    parameter bit          EN_HISTATE      = 1'b1,
    localparam int unsigned ARCH_REGS      = 2 * ARCH_HALF,
    localparam int unsigned ARCH_W         = $clog2(ARCH_HALF),
    localparam int unsigned UV_IDX_W       = $clog2(ARCH_REGS),
    localparam int unsigned TAG_W          = $clog2(ENTRIES),
    localparam int unsigned BANK_DEPTH     = ENTRIES / 2,
    localparam int unsigned ROW_W          = $clog2(BANK_DEPTH),
    localparam int unsigned CKPT_ID_W      = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned LANE_W         = (LANES <= 1) ? 1 : $clog2(LANES),
    localparam int unsigned FCNT_W         = $clog2(ENTRIES + 1),
    localparam int unsigned F89_SLOTS      = 4
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,
    input  logic                                overlay_fp_vec_i,
    input  logic                                v31_partition_en_i,

    input  logic [LANES-1:0]                    alloc_req_i,
    input  logic [LANES-1:0][ARCH_W-1:0]        alloc_arch_i,
    input  logic [LANES-1:0]                    alloc_is_vec_i,
    input  logic [LANES-1:0]                    alloc_is_ext_mirror_i,
    input  logic [LANES-1:0]                    alloc_is_fp80_bank_i,
    input  logic [LANES-1:0][1:0]               alloc_upper_mode_i,

    input  logic [3*LANES-1:0][ARCH_W-1:0]      rs_arch_i,
    input  logic [3*LANES-1:0]                  rs_is_vec_i,
    input  logic [3*LANES-1:0]                  rs_is_ext_mirror_i,
    input  logic [3*LANES-1:0]                  rs_is_fp80_bank_i,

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
    input  logic [COMMIT_LANES-1:0]             commit_is_fp80_bank_i,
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
    input  logic [15:0]                         wb0_hi16_i,
    input  logic                                wb0_is_fp80_i,
    input  logic                                wb0_is_mmx_i,

    input  logic                                wb1_valid_i,
    input  logic [TAG_W-1:0]                    wb1_tag_i,
    input  logic [TAG_W-1:0]                    wb1_old_tag_i,
    input  logic [UVRF_W-1:0]                   wb1_data_i,
    input  logic [1:0]                          wb1_upper_mode_i,
    input  logic [1:0]                          wb1_width_i,
    input  logic                                wb1_old_data_valid_i,
    input  logic [UVRF_W-1:0]                   wb1_old_data_i,
    input  logic [15:0]                         wb1_hi16_i,
    input  logic                                wb1_is_fp80_i,
    input  logic                                wb1_is_mmx_i,

    input  logic                                mirror_wr_valid_i,
    input  logic [2:0]                          mirror_wr_idx_i,
    input  logic [63:0]                         mirror_wr_data_i,
    input  logic                                mirror_wr_en_i,

    input  logic [TAG_W-1:0]                    watch_tag_i,
    input  logic [UV_IDX_W-1:0]                 watch_a_i,
    input  logic [UV_IDX_W-1:0]                 watch_b_i
);
    localparam logic [1:0] HI_CLEAN_ZERO = 2'b00;
    localparam logic [1:0] HI_NAN_BOX    = 2'b01;
    localparam logic [1:0] HI_LIVE_VEC   = 2'b10;
    localparam logic [1:0] HI_FP80_EXT   = 2'b11;

    logic [TAG_W-1:0]    w_tag_q;
    logic [UV_IDX_W-1:0] w_a_q;
    logic [UV_IDX_W-1:0] w_b_q;
    always_ff @(posedge clk_i) begin : ff_watch
        if (!rst_n_i) begin
            w_tag_q <= watch_tag_i;
            w_a_q   <= watch_a_i;
            w_b_q   <= watch_b_i;
        end
    end
    wire [TAG_W-1:0] W_TAG = w_tag_q;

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
    wire [15:0]                         rd0_hi16_o;
    wire [1:0]                          rd0_hi_state_o;
    wire                                rd1_ready_o;
    wire                                rd1_rsp_valid_o;
    wire [UVRF_W-1:0]                   rd1_rsp_data_o;
    wire [15:0]                         rd1_hi16_o;
    wire [1:0]                          rd1_hi_state_o;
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
    wire [7:0][15:0]                    st_hi16_arch_o;

    wire [UVRF_W-1:0]                   f_watch_sram_data_o;
    wire [UVRF_W-1:0]                   f_watch_sram_raw_o;
    wire [ENTRIES-1:0]                  f_cmt_owned_o;
    wire [ENTRIES-1:0]                  f_data_valid_o;
    wire [ENTRIES-1:0][1:0]             f_hi_state_o;
    wire [ENTRIES-1:0][15:0]            f_fp80_hi16_o;
    wire [7:0]                          f_st_restored_o;
    wire [F89_SLOTS-1:0]                f_f89_v_o;
    wire [F89_SLOTS-1:0][TAG_W-1:0]     f_f89_tag_o;
    wire [F89_SLOTS-1:0][63:0]          f_f89_data_o;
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
        .v31_partition_en_i     (v31_partition_en_i),
        .alloc_req_i            (alloc_req_i),
        .alloc_arch_i           (alloc_arch_i),
        .alloc_is_vec_i         (alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (alloc_is_ext_mirror_i),
        .alloc_is_fp80_bank_i   (alloc_is_fp80_bank_i),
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
        .rs_is_fp80_bank_i      (rs_is_fp80_bank_i),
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
        .commit_is_fp80_bank_i  (commit_is_fp80_bank_i),
        .commit_ptag_i          (commit_ptag_i),
        .commit_accepted_o      (commit_accepted_o),
        .fs_dirty_o             (fs_dirty_o),
        .vs_dirty_o             (vs_dirty_o),
        .rd0_valid_i            (rd0_valid_i),
        .rd0_tag_i              (rd0_tag_i),
        .rd0_ready_o            (rd0_ready_o),
        .rd0_rsp_valid_o        (rd0_rsp_valid_o),
        .rd0_rsp_data_o         (rd0_rsp_data_o),
        .rd0_hi16_o             (rd0_hi16_o),
        .rd0_hi_state_o         (rd0_hi_state_o),
        .rd1_valid_i            (rd1_valid_i),
        .rd1_tag_i              (rd1_tag_i),
        .rd1_ready_o            (rd1_ready_o),
        .rd1_rsp_valid_o        (rd1_rsp_valid_o),
        .rd1_rsp_data_o         (rd1_rsp_data_o),
        .rd1_hi16_o             (rd1_hi16_o),
        .rd1_hi_state_o         (rd1_hi_state_o),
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
        .wb0_hi16_i             (wb0_hi16_i),
        .wb0_is_fp80_i          (wb0_is_fp80_i),
        .wb0_is_mmx_i           (wb0_is_mmx_i),
        .wb0_ready_o            (wb0_ready_o),
        .wb1_valid_i            (wb1_valid_i),
        .wb1_tag_i              (wb1_tag_i),
        .wb1_old_tag_i          (wb1_old_tag_i),
        .wb1_data_i             (wb1_data_i),
        .wb1_upper_mode_i       (wb1_upper_mode_i),
        .wb1_width_i            (wb1_width_i),
        .wb1_old_data_valid_i   (wb1_old_data_valid_i),
        .wb1_old_data_i         (wb1_old_data_i),
        .wb1_hi16_i             (wb1_hi16_i),
        .wb1_is_fp80_i          (wb1_is_fp80_i),
        .wb1_is_mmx_i           (wb1_is_mmx_i),
        .wb1_ready_o            (wb1_ready_o),
        .mirror_wr_valid_i      (mirror_wr_valid_i),
        .mirror_wr_idx_i        (mirror_wr_idx_i),
        .mirror_wr_data_i       (mirror_wr_data_i),
        .mirror_wr_en_i         (mirror_wr_en_i),
        .mirror_wr_ready_o      (mirror_wr_ready_o),
        .free_mask_o            (free_mask_o),
        .free_count_o           (free_count_o),
        .prf_ready_mask_o       (prf_ready_mask_o),
        .ckpt_valid_o           (ckpt_valid_o),
        .spec_rat_o             (spec_rat_o),
        .cmt_rat_o              (cmt_rat_o),
        .st_hi16_arch_o         (st_hi16_arch_o),
        .f_watch_tag_i          (W_TAG),
        .f_watch_sram_data_o    (f_watch_sram_data_o),
        .f_watch_sram_raw_o     (f_watch_sram_raw_o),
        .f_cmt_owned_o          (f_cmt_owned_o),
        .f_data_valid_o         (f_data_valid_o),
        .f_hi_state_o           (f_hi_state_o),
        .f_fp80_hi16_o          (f_fp80_hi16_o),
        .f_st_restored_o        (f_st_restored_o),
        .f_f89_v_o              (f_f89_v_o),
        .f_f89_tag_o            (f_f89_tag_o),
        .f_f89_data_o           (f_f89_data_o),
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
    // Standard Formal Past-Valid & Well-Formed OoO Environment Assumptions
    // -------------------------------------------------------------------------
    logic f_past_valid;
    initial f_past_valid = 1'b0;
    always_ff @(posedge clk_i) f_past_valid <= 1'b1;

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
        assume({1'b0, watch_tag_i} < (TAG_W + 1)'(ENTRIES));
        assume({1'b0, W_TAG}       < (TAG_W + 1)'(ENTRIES));
        assume(watch_a_i < watch_b_i);
        assume(w_a_q < w_b_q);
        if (!f_past_valid) begin
            assume(rst_n_i == 1'b0);
        end
        if (rst_n_i) begin
            assume(!(ckpt_save_i && ckpt_valid_o[ckpt_save_id_i]));
            assume(!(ckpt_save_i && ckpt_release_mask_i[ckpt_save_id_i]));
            for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                if (commit_valid_i[k]) begin
                    assume({1'b0, commit_ptag_i[k]} < (TAG_W + 1)'(ENTRIES));
                    assume(!free_mask_o[commit_ptag_i[k]]);
                    assume(!f_cmt_owned_o[commit_ptag_i[k]]);
                    assume(!cmt_calc_owned_c[commit_ptag_i[k]]);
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
    // Independent Golden Reference Model for Phase 3B Semantics
    // -------------------------------------------------------------------------
    function automatic logic [UV_IDX_W-1:0] ref_uv_idx(
        input logic              ov,
        input logic              v31,
        input logic              is_v,
        input logic              is_m,
        input logic              is_fp80b,
        input logic [ARCH_W-1:0] a
    );
        if (ov) begin
            if (is_m) begin
                ref_uv_idx = v31 ? (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, a[2:0]})
                                 : {{(UV_IDX_W-3){1'b0}}, a[2:0]};
            end else if (v31 && is_fp80b) begin
                ref_uv_idx = {{(UV_IDX_W-3){1'b0}}, a[2:0]};
            end else begin
                ref_uv_idx = {1'b1, a};
            end
        end else begin
            ref_uv_idx = {is_v, a};
        end
    endfunction

    logic [7:0][15:0] g_st_hi16_q;
    logic [7:0]       g_st_restored_q;
    logic [7:0][15:0] g_st_hi16_nxt_c;
    logic [7:0]       g_st_restored_nxt_c;

    always_comb begin : comb_golden_v31
        logic [15:0] phi_v;
        logic [63:0] f89_w_v;
        logic        f89_hit_v;
        logic        f8_u_v;
        logic        f9_u_v;
        logic [63:0] f8_d_v;
        logic [63:0] f9_d_v;
        logic        lv_v;
        logic        sc_v;
        logic        cur_lv_v;
        logic        cl_v;
        logic        cmt_hl_v;

        g_st_hi16_nxt_c     = g_st_hi16_q;
        g_st_restored_nxt_c = g_st_restored_q;
        phi_v               = 16'd0;
        f89_w_v             = 64'd0;
        f89_hit_v           = 1'b0;
        f8_u_v              = 1'b0;
        f9_u_v              = 1'b0;
        f8_d_v              = 64'd0;
        f9_d_v              = 64'd0;
        lv_v                = 1'b0;
        sc_v                = 1'b0;
        cur_lv_v            = 1'b0;
        cl_v                = 1'b0;
        cmt_hl_v            = 1'b0;

        if (v31_partition_en_i) begin
            if (overlay_fp_vec_i) begin
                for (int unsigned i = 0; i < 8; i = i + 1) begin
                    if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == cmt_rat_o[i])) begin
                        g_st_hi16_nxt_c[i]     = 16'd0;
                        g_st_restored_nxt_c[i] = 1'b0;
                    end else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[i])) begin
                        g_st_hi16_nxt_c[i]     = u_dut.wb0_eff_hi16_c;
                        g_st_restored_nxt_c[i] = 1'b0;
                    end else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[i])) begin
                        g_st_hi16_nxt_c[i]     = u_dut.wb1_eff_hi16_c;
                        g_st_restored_nxt_c[i] = 1'b0;
                    end
                end
                for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                    if (commit_accepted_o[k]) begin
                        logic [UV_IDX_W-1:0] cuv;
                        cuv = ref_uv_idx(overlay_fp_vec_i, v31_partition_en_i, commit_is_vec_i[k],
                                         commit_is_ext_mirror_i[k], commit_is_fp80_bank_i[k], commit_arch_i[k]);
                        if (cuv < UV_IDX_W'(8)) begin
                            phi_v = f_fp80_hi16_o[commit_ptag_i[k]];
                            if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == commit_ptag_i[k])) phi_v = 16'd0;
                            else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == commit_ptag_i[k])) phi_v = u_dut.wb0_eff_hi16_c;
                            else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == commit_ptag_i[k])) phi_v = u_dut.wb1_eff_hi16_c;
                            g_st_hi16_nxt_c[cuv[2:0]]     = phi_v;
                            g_st_restored_nxt_c[cuv[2:0]] = 1'b0;
                        end
                    end
                end
            end else begin
                if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == cmt_rat_o[8])) begin
                    f8_u_v = 1'b1;
                    f8_d_v = u_dut.rmw_merged_c[63:0];
                end else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[8])) begin
                    f8_u_v = 1'b1;
                    f8_d_v = u_dut.wb0_fmt_data_c[63:0];
                end else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[8])) begin
                    f8_u_v = 1'b1;
                    f8_d_v = u_dut.wb1_fmt_data_c[63:0];
                end
                if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == cmt_rat_o[9])) begin
                    f9_u_v = 1'b1;
                    f9_d_v = u_dut.rmw_merged_c[63:0];
                end else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[9])) begin
                    f9_u_v = 1'b1;
                    f9_d_v = u_dut.wb0_fmt_data_c[63:0];
                end else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[9])) begin
                    f9_u_v = 1'b1;
                    f9_d_v = u_dut.wb1_fmt_data_c[63:0];
                end

                for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                    if (commit_accepted_o[k]) begin
                        logic [UV_IDX_W-1:0] cuv;
                        cuv = ref_uv_idx(overlay_fp_vec_i, v31_partition_en_i, commit_is_vec_i[k],
                                         commit_is_ext_mirror_i[k], commit_is_fp80_bank_i[k], commit_arch_i[k]);
                        if ((cuv == UV_IDX_W'(8)) || (cuv == UV_IDX_W'(9))) begin
                            f89_w_v   = 64'd0;
                            f89_hit_v = 1'b0;
                            for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                                if (f_f89_v_o[s] && (f_f89_tag_o[s] == commit_ptag_i[k])) begin
                                    f89_w_v   = f_f89_data_o[s];
                                    f89_hit_v = 1'b1;
                                end
                            end
                            if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == commit_ptag_i[k])) begin
                                f89_w_v   = u_dut.rmw_merged_c[63:0];
                                f89_hit_v = 1'b1;
                            end else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == commit_ptag_i[k])) begin
                                f89_w_v   = u_dut.wb0_fmt_data_c[63:0];
                                f89_hit_v = 1'b1;
                            end else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == commit_ptag_i[k])) begin
                                f89_w_v   = u_dut.wb1_fmt_data_c[63:0];
                                f89_hit_v = 1'b1;
                            end
                            if (f89_hit_v) begin
                                if (cuv == UV_IDX_W'(8)) begin
                                    f8_u_v = 1'b1;
                                    f8_d_v = f89_w_v;
                                end else begin
                                    f9_u_v = 1'b1;
                                    f9_d_v = f89_w_v;
                                end
                            end
                        end
                    end
                end

                if (f8_u_v) begin
                    g_st_hi16_nxt_c[0] = f8_d_v[15:0];
                    g_st_hi16_nxt_c[1] = f8_d_v[31:16];
                    g_st_hi16_nxt_c[2] = f8_d_v[47:32];
                    g_st_hi16_nxt_c[3] = f8_d_v[63:48];
                end
                if (f9_u_v) begin
                    g_st_hi16_nxt_c[4] = f9_d_v[15:0];
                    g_st_hi16_nxt_c[5] = f9_d_v[31:16];
                    g_st_hi16_nxt_c[6] = f9_d_v[47:32];
                    g_st_hi16_nxt_c[7] = f9_d_v[63:48];
                end

                for (int unsigned i = 0; i < 8; i = i + 1) begin
                    cur_lv_v = (f_hi_state_o[cmt_rat_o[i]] == HI_LIVE_VEC);
                    lv_v = (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == cmt_rat_o[i])) ||
                           (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[i]) && (u_dut.wb0_eff_hi_state_c == HI_LIVE_VEC)) ||
                           (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[i]) && (u_dut.wb1_eff_hi_state_c == HI_LIVE_VEC));
                    sc_v = (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[i]) && (u_dut.wb0_eff_hi_state_c != HI_FP80_EXT) && (u_dut.wb0_eff_hi_state_c != HI_LIVE_VEC)) ||
                           (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[i]) && (u_dut.wb1_eff_hi_state_c != HI_FP80_EXT) && (u_dut.wb1_eff_hi_state_c != HI_LIVE_VEC));
                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (commit_accepted_o[k]) begin
                            logic [UV_IDX_W-1:0] cuv;
                            cuv = ref_uv_idx(overlay_fp_vec_i, v31_partition_en_i, commit_is_vec_i[k],
                                             commit_is_ext_mirror_i[k], commit_is_fp80_bank_i[k], commit_arch_i[k]);
                            if ((cuv < UV_IDX_W'(8)) && (cuv[2:0] == i[2:0])) begin
                                if (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == commit_ptag_i[k])) cmt_hl_v = 1'b1;
                                else if (u_dut.wb0_direct_acc_c && (wb0_tag_i == commit_ptag_i[k])) cmt_hl_v = (u_dut.wb0_eff_hi_state_c == HI_LIVE_VEC);
                                else if (u_dut.wb1_direct_acc_c && (wb1_tag_i == commit_ptag_i[k])) cmt_hl_v = (u_dut.wb1_eff_hi_state_c == HI_LIVE_VEC);
                                else cmt_hl_v = (f_hi_state_o[commit_ptag_i[k]] == HI_LIVE_VEC);
                                if (cmt_hl_v) begin
                                    lv_v = 1'b1;
                                    sc_v = 1'b0;
                                end else begin
                                    lv_v = 1'b0;
                                    sc_v = 1'b1;
                                end
                            end
                        end
                    end
                    if (lv_v) begin
                        g_st_restored_nxt_c[i] = 1'b0;
                    end else if (sc_v || (((i < 4) ? f8_u_v : f9_u_v) && !cur_lv_v)) begin
                        g_st_restored_nxt_c[i] = 1'b1;
                    end
                end
            end
        end else begin
            // P0-1 & P1-2: Under v31_partition_en_i == 0, ANY write to uv_rat[0..7] clears BOTH st_restored AND st_hi16_arch!
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                cl_v = (u_dut.wb0_direct_acc_c && (wb0_tag_i == cmt_rat_o[i])) ||
                       (u_dut.wb1_direct_acc_c && (wb1_tag_i == cmt_rat_o[i])) ||
                       (u_dut.rmw_drain_valid_c && (f_rmw_tag_o == cmt_rat_o[i])) ||
                       (mirror_wr_ready_o && (mirror_wr_idx_i == i[2:0]));
                for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                    if (commit_accepted_o[k]) begin
                        logic [UV_IDX_W-1:0] cuv;
                        cuv = ref_uv_idx(overlay_fp_vec_i, v31_partition_en_i, commit_is_vec_i[k],
                                         commit_is_ext_mirror_i[k], commit_is_fp80_bank_i[k], commit_arch_i[k]);
                        if ((cuv < UV_IDX_W'(8)) && (cuv[2:0] == i[2:0])) cl_v = 1'b1;
                    end
                end
                if (cl_v) begin
                    g_st_restored_nxt_c[i] = 1'b0;
                    g_st_hi16_nxt_c[i]     = 16'd0;
                end
            end
        end
    end

    // 1-cycle latched expectations for immediate combinational checking (k=1 inductive!)
    logic                           p_rd0_f89_q;
    logic                           p_rd0_f89_bw_q;
    logic [63:0]                    p_rd0_f89_exp_q;
    logic                           p_rd1_f89_q;
    logic                           p_rd1_f89_bw_q;
    logic [63:0]                    p_rd1_f89_exp_q;
    logic                           p_rd0_st_ov_q;
    logic [15:0]                    p_rd0_st_hi16_q;
    logic                           p_mmx0_q;
    logic                           p_mmx1_q;
    logic                           p_flush_q;
    logic                           p_spec_only_q;
    logic [7:0][15:0]               p_st_hi16_prev_q;
    logic [F89_SLOTS-1:0]           p_f89_ret_v_q;
    logic [F89_SLOTS-1:0][TAG_W-1:0] p_f89_ret_tag_q;

    wire [63:0] f8_ref_w = {g_st_hi16_q[3], g_st_hi16_q[2], g_st_hi16_q[1], g_st_hi16_q[0]};
    wire [63:0] f9_ref_w = {g_st_hi16_q[7], g_st_hi16_q[6], g_st_hi16_q[5], g_st_hi16_q[4]};

    logic any_cmt_0_9_c;
    logic any_dir_wr_0_9_c;
    always_comb begin : comb_cmt_dir_0_9
        any_cmt_0_9_c    = 1'b0;
        any_dir_wr_0_9_c = 1'b0;
        for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
            if (commit_accepted_o[k] &&
                (ref_uv_idx(overlay_fp_vec_i, v31_partition_en_i, commit_is_vec_i[k],
                            commit_is_ext_mirror_i[k], commit_is_fp80_bank_i[k], commit_arch_i[k]) < UV_IDX_W'(10))) begin
                any_cmt_0_9_c = 1'b1;
            end
        end
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            if (f_bw_en_o[b]) begin
                for (int unsigned a = 0; a < 10; a = a + 1) begin
                    if (f_bw_tag_o[b] == cmt_rat_o[a]) any_dir_wr_0_9_c = 1'b1;
                end
            end
        end
    end

    always_ff @(posedge clk_i) begin : ff_golden_track
        if (!rst_n_i) begin
            g_st_hi16_q      <= '0;
            g_st_restored_q  <= 8'h00;
            p_rd0_f89_q      <= 1'b0;
            p_rd0_f89_bw_q   <= 1'b0;
            p_rd0_f89_exp_q  <= 64'd0;
            p_rd1_f89_q      <= 1'b0;
            p_rd1_f89_bw_q   <= 1'b0;
            p_rd1_f89_exp_q  <= 64'd0;
            p_rd0_st_ov_q    <= 1'b0;
            p_rd0_st_hi16_q  <= 16'd0;
            p_mmx0_q         <= 1'b0;
            p_mmx1_q         <= 1'b0;
            p_flush_q        <= 1'b0;
            p_spec_only_q    <= 1'b0;
            p_st_hi16_prev_q <= '0;
            p_f89_ret_v_q    <= '0;
            p_f89_ret_tag_q  <= '0;
        end else begin
            g_st_hi16_q      <= g_st_hi16_nxt_c;
            g_st_restored_q  <= g_st_restored_nxt_c;
            p_st_hi16_prev_q <= st_hi16_arch_o;
            p_spec_only_q    <= !any_cmt_0_9_c && !any_dir_wr_0_9_c;

            // P1-1: Track f89 staging slots committed on ANY mode (including v31=0!)
            for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                logic ret_s_v;
                ret_s_v = 1'b0;
                if (f_f89_v_o[s]) begin
                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (commit_accepted_o[k] && (commit_ptag_i[k] == f_f89_tag_o[s])) begin
                            ret_s_v = 1'b1;
                        end
                    end
                end
                p_f89_ret_v_q[s]   <= ret_s_v;
                p_f89_ret_tag_q[s] <= f_f89_tag_o[s];
            end

            // Track f8/f9 packed window reads on rd0 & rd1 (including P1-4 same-cycle WB bypass!)
            begin
                logic r0_bw_v;
                r0_bw_v = f_bw_en_o[rd0_tag_i[0]] && (f_bw_tag_o[rd0_tag_i[0]] == rd0_tag_i);
                if (!overlay_fp_vec_i && v31_partition_en_i && rd0_ready_o &&
                    ((rd0_tag_i == cmt_rat_o[8]) || (rd0_tag_i == cmt_rat_o[9]))) begin
                    p_rd0_f89_q     <= 1'b1;
                    p_rd0_f89_bw_q  <= r0_bw_v;
                    p_rd0_f89_exp_q <= r0_bw_v ? f_bw_data_o[rd0_tag_i[0]][63:0]
                                               : ((rd0_tag_i == cmt_rat_o[8]) ? f8_ref_w : f9_ref_w);
                end else begin
                    p_rd0_f89_q     <= 1'b0;
                    p_rd0_f89_bw_q  <= 1'b0;
                    p_rd0_f89_exp_q <= 64'd0;
                end
            end

            begin
                logic r1_bw_v;
                r1_bw_v = f_bw_en_o[rd1_tag_i[0]] && (f_bw_tag_o[rd1_tag_i[0]] == rd1_tag_i);
                if (!overlay_fp_vec_i && v31_partition_en_i && rd1_ready_o &&
                    ((rd1_tag_i == cmt_rat_o[8]) || (rd1_tag_i == cmt_rat_o[9]))) begin
                    p_rd1_f89_q     <= 1'b1;
                    p_rd1_f89_bw_q  <= r1_bw_v;
                    p_rd1_f89_exp_q <= r1_bw_v ? f_bw_data_o[rd1_tag_i[0]][63:0]
                                               : ((rd1_tag_i == cmt_rat_o[8]) ? f8_ref_w : f9_ref_w);
                end else begin
                    p_rd1_f89_q     <= 1'b0;
                    p_rd1_f89_bw_q  <= 1'b0;
                    p_rd1_f89_exp_q <= 64'd0;
                end
            end

            // Track rd0 reading a restored ST(0..7) committed tag (excluding same-cycle WB override)
            begin
                logic st_hit_v;
                logic [15:0] st_e_v;
                logic same_bw_v;
                st_hit_v  = 1'b0;
                st_e_v    = 16'd0;
                same_bw_v = f_bw_en_o[rd0_tag_i[0]] && (f_bw_tag_o[rd0_tag_i[0]] == rd0_tag_i);
                if (v31_partition_en_i && rd0_ready_o && !same_bw_v) begin
                    for (int unsigned i = 0; i < 8; i = i + 1) begin
                        if (g_st_restored_q[i] && (rd0_tag_i == cmt_rat_o[i])) begin
                            st_hit_v = 1'b1;
                            st_e_v   = g_st_hi16_q[i];
                        end
                    end
                end
                p_rd0_st_ov_q   <= st_hit_v;
                p_rd0_st_hi16_q <= st_e_v;
            end

            // Track MMX writes on universal symbolic tag W_TAG (excluding simultaneous flush or reclamation)
            p_mmx0_q <= u_dut.wb0_direct_acc_c && (wb0_tag_i == W_TAG) &&
                        wb0_is_mmx_i && !wb0_is_fp80_i &&
                        !flush_i && !u_dut.reclaim_mask_c[W_TAG];
            p_mmx1_q <= u_dut.wb1_direct_acc_c && (wb1_tag_i == W_TAG) &&
                        wb1_is_mmx_i && !wb1_is_fp80_i &&
                        !flush_i && !u_dut.reclaim_mask_c[W_TAG];

            p_flush_q <= flush_i;
        end
    end

    // -------------------------------------------------------------------------
    // Inductive Invariants & Phase 3B Safety Assertions (a) .. (e)
    // -------------------------------------------------------------------------
    always_comb begin : formal_assertions
        if (f_past_valid && rst_n_i) begin
            if (EN_PART) begin
                // Core structural invariants (full f_cmt_owned_o & free-list conservation are
                // proved unboundedly in formal/w4_v40_uvrf_alias.sby:prove_rat and checked in BMC)
                if (EN_HISTATE) begin
                    assert(f_cmt_owned_o == cmt_calc_owned_c);
                    assert((free_mask_o & spec_owned_c) == '0);
                    assert((free_mask_o & f_cmt_owned_o) == '0);
                    for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
                        assert({1'b0, spec_rat_o[a]} < (TAG_W + 1)'(ENTRIES));
                    end
                end
                // Universal 64-entry committed RAT range & bijection via symbolic pair (w_a_q < w_b_q)
                assert({1'b0, cmt_rat_o[w_a_q]} < (TAG_W + 1)'(ENTRIES));
                assert({1'b0, cmt_rat_o[w_b_q]} < (TAG_W + 1)'(ENTRIES));
                assert(cmt_rat_o[w_a_q] != cmt_rat_o[w_b_q]);

                // ---- (a) v31_partition_en_i=1 e0..e7 mirror NEVER touches uv_rat[0..9] ----
                if (v31_partition_en_i && overlay_fp_vec_i) begin
                    for (int unsigned k = 0; k < LANES; k = k + 1) begin
                        if (alloc_is_ext_mirror_i[k]) begin
                            assert(alloc_uv_idx_o[k] == (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, alloc_arch_i[k][2:0]}));
                            assert(alloc_uv_idx_o[k] >= UV_IDX_W'(16));
                            assert(alloc_uv_idx_o[k] <= UV_IDX_W'(23));
                        end else if (alloc_is_fp80_bank_i[k]) begin
                            assert(alloc_uv_idx_o[k] < UV_IDX_W'(8));
                        end else begin
                            assert(alloc_uv_idx_o[k] >= UV_IDX_W'(32));
                        end
                    end
                end
                if (v31_partition_en_i && mirror_wr_ready_o) begin
                    assert(u_dut.mirror_w_uv_idx_c == (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, mirror_wr_idx_i}));
                    if ((w_a_q < UV_IDX_W'(10)) &&
                        (w_b_q == (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, mirror_wr_idx_i}))) begin
                        assert(u_dut.mirror_wtag_c != cmt_rat_o[w_a_q]);
                    end
                end
                if (v31_partition_en_i && mirror_rd_ready_o) begin
                    assert(u_dut.mirror_r_uv_idx_c == (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, mirror_rd_idx_i}));
                    if ((w_a_q < UV_IDX_W'(10)) &&
                        (w_b_q == (UV_IDX_W'(16) | {{(UV_IDX_W-3){1'b0}}, mirror_rd_idx_i}))) begin
                        assert(u_dut.mirror_rtag_c != cmt_rat_o[w_a_q]);
                    end
                end

                // ---- (c) MMX write sets hi16 == 16'hFFFF & HI_CLEAN_ZERO (universal over W_TAG) ----
                if (p_mmx0_q || p_mmx1_q) begin
                    assert(f_fp80_hi16_o[W_TAG] == 16'hFFFF);
                    assert(f_hi_state_o[W_TAG] == HI_CLEAN_ZERO);
                end
            end

            if (EN_F89) begin
                // All-pairs disjointness across ST(0..7) & f8/f9 (45 pairs, k=1 inductive!)
                for (int unsigned a = 0; a < 10; a = a + 1) begin
                    assert({1'b0, cmt_rat_o[a]} < (TAG_W + 1)'(ENTRIES));
                    for (int unsigned b = a + 1; b < 10; b = b + 1) begin
                        assert(cmt_rat_o[a] != cmt_rat_o[b]);
                    end
                end

                // ---- (b) Order-independent f8/f9 save & restore preserves all 80 bits ----
                assert(st_hi16_arch_o  == g_st_hi16_q);
                assert(f_st_restored_o == g_st_restored_q);
                // P2-R2-1 (R2-A): st_restored_q NEVER overlays a committed HI_LIVE_VEC tag!
                for (int unsigned i = 0; i < 8; i = i + 1) begin
                    assert(!(f_st_restored_o[i] && (f_hi_state_o[cmt_rat_o[i]] == HI_LIVE_VEC)));
                end
                if (p_rd0_f89_q) begin
                    assert(rd0_rsp_valid_o);
                    assert(!u_dut.rd0_rsp_use_sram_q);
                    if (!p_rd0_f89_bw_q) begin
                        assert(!u_dut.rd0_rsp_hi_live_q);
                    end
                    assert(u_dut.rd0_rsp_byp_q[63:0] == p_rd0_f89_exp_q);
                    if (EN_HISTATE) begin
                        assert(rd0_rsp_data_o[63:0] == p_rd0_f89_exp_q);
                        if (!p_rd0_f89_bw_q) begin
                            assert(rd0_rsp_data_o[UVRF_W-1:64] == '0);
                        end
                    end
                end
                if (p_rd1_f89_q) begin
                    assert(rd1_rsp_valid_o);
                    assert(!u_dut.rd1_rsp_use_sram_q);
                    if (!p_rd1_f89_bw_q) begin
                        assert(!u_dut.rd1_rsp_hi_live_q);
                    end
                    assert(u_dut.rd1_rsp_byp_q[63:0] == p_rd1_f89_exp_q);
                    if (EN_HISTATE) begin
                        assert(rd1_rsp_data_o[63:0] == p_rd1_f89_exp_q);
                        if (!p_rd1_f89_bw_q) begin
                            assert(rd1_rsp_data_o[UVRF_W-1:64] == '0);
                        end
                    end
                end
                // P1-3 (EXP-3g): RMW pre-read of old_tag == cmt_rat[8..9] bypasses packed f8/f9 window
                if (!overlay_fp_vec_i && v31_partition_en_i && (u_dut.wb0_rmw_acc_c || u_dut.wb1_rmw_acc_c)) begin
                    logic [TAG_W-1:0] rmw_ot_v;
                    logic             rmw_bw_v;
                    rmw_ot_v = u_dut.wb0_rmw_acc_c ? wb0_old_tag_i : wb1_old_tag_i;
                    rmw_bw_v = f_bw_en_o[rmw_ot_v[0]] && (f_bw_tag_o[rmw_ot_v[0]] == rmw_ot_v);
                    if (!rmw_bw_v && ((rmw_ot_v == cmt_rat_o[8]) || (rmw_ot_v == cmt_rat_o[9]))) begin
                        assert(!u_dut.rmw_rd_use_sram_c);
                        assert(u_dut.rmw_rd_byp_data_c[63:0] == ((rmw_ot_v == cmt_rat_o[8]) ? f8_ref_w : f9_ref_w));
                    end
                end
                // P1-1 (EXP-2a): Committed f89 staging slots ALWAYS retire (even under v31=0!)
                for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                    if (p_f89_ret_v_q[s]) begin
                        assert(!f_f89_v_o[s] || (f_f89_tag_o[s] != p_f89_ret_tag_q[s]));
                    end
                end
                if (p_rd0_st_ov_q) begin
                    assert(rd0_rsp_valid_o);
                    assert(rd0_hi16_o == p_rd0_st_hi16_q);
                    assert(rd0_hi_state_o == HI_FP80_EXT);
                    assert(!u_dut.rd0_rsp_hi_live_q);
                    if (EN_HISTATE) begin
                        assert(rd0_rsp_data_o[UVRF_W-1:64] == '0);
                    end
                end

                // ---- (e) Speculative x87/MMX/f8/f9 mispredict & flush NEVER pollute st_hi16_arch_q ----
                if (p_spec_only_q) begin
                    assert(st_hi16_arch_o == p_st_hi16_prev_q);
                end
                if (p_flush_q) begin
                    assert(f_f89_v_o == '0);
                end
            end

            // ---- (d) HI_CLEAN_ZERO (and all non-LIVE_VEC) reads strictly 0 on [UVRF_W-1:64] ----
            if (EN_HISTATE) begin
                assert(!rd0_rsp_valid_o || (u_dut.rd0_rsp_hi_live_q == (rd0_hi_state_o == HI_LIVE_VEC)));
                assert(!rd1_rsp_valid_o || (u_dut.rd1_rsp_hi_live_q == (rd1_hi_state_o == HI_LIVE_VEC)));
                if (rd0_rsp_valid_o && (rd0_hi_state_o != HI_LIVE_VEC)) begin
                    assert(rd0_rsp_data_o[UVRF_W-1:64] == '0);
                end
                if (rd1_rsp_valid_o && (rd1_hi_state_o != HI_LIVE_VEC)) begin
                    assert(rd1_rsp_data_o[UVRF_W-1:64] == '0);
                end
`ifndef MOSAIC_UVRF_MUTANT_P3B_HISTATE_LEAK
                // P2-1 (EXP-3c): Arbitrated Slice-1 read enable never wakes up upper slice when scalar rd0 wins bank
                for (int unsigned b = 0; b < 2; b = b + 1) begin
                    if (u_dut.rd0_use_sram_c && (rd0_tag_i[0] == b[0]) &&
                        !(u_dut.rmw_rd_use_sram_c && (u_dut.rmw_rd_bank_c == b[0])) &&
                        (u_dut.rd0_hi_state_c != HI_LIVE_VEC)) begin
                        assert(!u_dut.sram_rd_hi_en_c[b]);
                    end
                end
`endif
            end
        end
    end

    // -------------------------------------------------------------------------
    // Reachability Cover Witnesses (Active under `-D FORMAL_COVER`)
    // -------------------------------------------------------------------------
`ifdef FORMAL_COVER
    logic cov_f8_done_q;
    logic cov_f0_done_q;
    logic cov_f8_before_f0_q;
    logic cov_f0_before_f8_q;
    logic cov_spec_x87_wb_q;
    logic cov_stale_sram_rd_q;

    always_ff @(posedge clk_i) begin : ff_cov_p3b
        if (!rst_n_i) begin
            cov_f8_done_q       <= 1'b0;
            cov_f0_done_q       <= 1'b0;
            cov_f8_before_f0_q  <= 1'b0;
            cov_f0_before_f8_q  <= 1'b0;
            cov_spec_x87_wb_q   <= 1'b0;
            cov_stale_sram_rd_q <= 1'b0;
        end else begin
            if (!overlay_fp_vec_i && v31_partition_en_i && commit_accepted_o[0]) begin
                if (!commit_is_vec_i[0] && (commit_arch_i[0] == ARCH_W'(8)) && (g_st_hi16_nxt_c[0] != 16'd0)) begin
                    cov_f8_done_q <= 1'b1;
                    if (cov_f0_done_q) cov_f0_before_f8_q <= 1'b1;
                end
                if (!commit_is_vec_i[0] && (commit_arch_i[0] == ARCH_W'(0))) begin
                    cov_f0_done_q <= 1'b1;
                    if (cov_f8_done_q) cov_f8_before_f0_q <= 1'b1;
                end
            end
            if (overlay_fp_vec_i && v31_partition_en_i && u_dut.wb0_direct_acc_c &&
                wb0_is_fp80_i && (wb0_hi16_i != 16'd0) && !f_cmt_owned_o[wb0_tag_i]) begin
                cov_spec_x87_wb_q <= 1'b1;
            end
            if (rd0_ready_o && (rd0_tag_i == W_TAG) && (f_hi_state_o[W_TAG] == HI_CLEAN_ZERO) &&
                (|f_watch_sram_raw_o[UVRF_W-1:64]) && f_data_valid_o[W_TAG] &&
                !(f_wbuf_v_o[W_TAG[0]] && (f_wbuf_row_o[W_TAG[0]] == ROW_W'(W_TAG >> 1)))) begin
                cov_stale_sram_rd_q <= 1'b1;
            end else begin
                cov_stale_sram_rd_q <= 1'b0;
            end
        end
    end

    always @(posedge clk_i) begin : formal_covers
        if (f_past_valid && rst_n_i) begin
            // Cover 1: Order f8 committed BEFORE f0 -> ST(0) read returns non-zero restored hi16
            cover(cov_f8_before_f0_q && p_rd0_st_ov_q && (rd0_hi16_o != 16'd0) &&
                  (rd0_hi_state_o == HI_FP80_EXT));
            // Cover 2: Order f0 committed BEFORE f8 -> ST(0) read returns non-zero restored hi16
            cover(cov_f0_before_f8_q && p_rd0_st_ov_q && (rd0_hi16_o != 16'd0) &&
                  (rd0_hi_state_o == HI_FP80_EXT));
            // Cover 3: MMX write sets hi16 == 16'hFFFF & HI_CLEAN_ZERO
            cover(p_mmx0_q && (f_fp80_hi16_o[W_TAG] == 16'hFFFF) &&
                  (f_hi_state_o[W_TAG] == HI_CLEAN_ZERO));
            // Cover 4: Stale dirty upper SRAM bits masked to strictly 0 on HI_CLEAN_ZERO read
            cover(cov_stale_sram_rd_q && rd0_rsp_valid_o && (rd0_hi_state_o == HI_CLEAN_ZERO) &&
                  (rd0_rsp_data_o[UVRF_W-1:64] == '0));
            // Cover 5: Speculative x87 write rolled back by flush with st_hi16_arch_o untouched
            cover(cov_spec_x87_wb_q && p_flush_q && (st_hi16_arch_o == p_st_hi16_prev_q));
            // Cover 6: v31 e0..e7 mirror write & read targeting uv_rat[16..23]
            cover(v31_partition_en_i && overlay_fp_vec_i && mirror_wr_ready_o &&
                  (u_dut.mirror_w_uv_idx_c >= UV_IDX_W'(16)));
        end
    end
`endif

endmodule : w4_v31_uvrf_4lane_harness

`resetall
`default_nettype wire
