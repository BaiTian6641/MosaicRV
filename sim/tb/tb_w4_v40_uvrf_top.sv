// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v4.0 Wave 1A -- Combined Verilator Verification Top
//   1. `mosaic_uvrf` UVRF_W=128 lockstep H0 (`USE_ICS55_HARD_SRAM=0`) == H1 (`=1`)
//   2. `mosaic_uvrf` UVRF_W=256 lockstep H0 (`USE_ICS55_HARD_SRAM=0`) == H1 (`=1`)
//   3. `mosaic_rename` 48-RAT (`EXT_ARCH_REGS=16`, `DUAL_DST_MODE=1`,
//      `PIPE_RENAME=1`, `NUM_BR_CKPT=8`) for both PRF=160 and PRF=192 builds
// ============================================================================

`resetall
`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module tb_w4_v40_uvrf_top (
    input  logic         clk_i,
    input  logic         rst_n_i,

    // =========================================================================
    // 1. UVRF 128-bit Lockstep (H0 behavioral vs H1 ICS55 64x128 hard SRAM)
    // =========================================================================
    input  logic         uv128_overlay_i,
    input  logic [3:0]   uv128_alloc_req_i,
    input  logic [19:0]  uv128_alloc_arch_i,
    input  logic [3:0]   uv128_alloc_is_vec_i,
    input  logic [3:0]   uv128_alloc_is_ext_mirror_i,
    input  logic [7:0]   uv128_alloc_upper_mode_i,
    output logic         uv128_alloc_ready_o,
    output logic [3:0]   uv128_alloc_accepted_o,
    output logic [27:0]  uv128_alloc_new_ptag_o,
    output logic [27:0]  uv128_alloc_old_ptag_o,
    output logic [3:0]   uv128_alloc_needs_old_o,
    output logic [23:0]  uv128_alloc_uv_idx_o,

    input  logic [59:0]  uv128_rs_arch_i,
    input  logic [11:0]  uv128_rs_is_vec_i,
    input  logic [11:0]  uv128_rs_is_ext_mirror_i,
    output logic [83:0]  uv128_rs_ptag_o,
    output logic [11:0]  uv128_rs_ready_o,
    output logic [11:0]  uv128_rs_bypass_o,

    input  logic         uv128_ckpt_save_i,
    input  logic [2:0]   uv128_ckpt_save_id_i,
    input  logic         uv128_ckpt_save_at_lane_en_i,
    input  logic [1:0]   uv128_ckpt_save_lane_i,
    input  logic         uv128_ckpt_restore_i,
    input  logic [2:0]   uv128_ckpt_restore_id_i,
    input  logic [7:0]   uv128_ckpt_release_mask_i,
    input  logic         uv128_flush_i,

    input  logic [3:0]   uv128_commit_valid_i,
    input  logic [19:0]  uv128_commit_arch_i,
    input  logic [3:0]   uv128_commit_is_vec_i,
    input  logic [3:0]   uv128_commit_is_ext_mirror_i,
    input  logic [27:0]  uv128_commit_ptag_i,
    output logic [3:0]   uv128_commit_accepted_o,
    output logic         uv128_fs_dirty_o,
    output logic         uv128_vs_dirty_o,

    input  logic         uv128_rd0_valid_i,
    input  logic [6:0]   uv128_rd0_tag_i,
    output logic         uv128_rd0_ready_o,
    output logic         uv128_rd0_rsp_valid_o,
    output logic [127:0] uv128_rd0_rsp_data_o,

    input  logic         uv128_rd1_valid_i,
    input  logic [6:0]   uv128_rd1_tag_i,
    output logic         uv128_rd1_ready_o,
    output logic         uv128_rd1_rsp_valid_o,
    output logic [127:0] uv128_rd1_rsp_data_o,

    input  logic         uv128_mirror_rd_valid_i,
    input  logic [2:0]   uv128_mirror_rd_idx_i,
    output logic         uv128_mirror_rd_ready_o,
    output logic         uv128_mirror_rd_rsp_valid_o,
    output logic [63:0]  uv128_mirror_rd_rsp_data_o,

    input  logic         uv128_wb0_valid_i,
    input  logic [6:0]   uv128_wb0_tag_i,
    input  logic [6:0]   uv128_wb0_old_tag_i,
    input  logic [127:0] uv128_wb0_data_i,
    input  logic [1:0]   uv128_wb0_upper_mode_i,
    input  logic [1:0]   uv128_wb0_width_i,
    input  logic         uv128_wb0_old_data_valid_i,
    input  logic [127:0] uv128_wb0_old_data_i,
    output logic         uv128_wb0_ready_o,

    input  logic         uv128_wb1_valid_i,
    input  logic [6:0]   uv128_wb1_tag_i,
    input  logic [6:0]   uv128_wb1_old_tag_i,
    input  logic [127:0] uv128_wb1_data_i,
    input  logic [1:0]   uv128_wb1_upper_mode_i,
    input  logic [1:0]   uv128_wb1_width_i,
    input  logic         uv128_wb1_old_data_valid_i,
    input  logic [127:0] uv128_wb1_old_data_i,
    output logic         uv128_wb1_ready_o,

    input  logic         uv128_mirror_wr_valid_i,
    input  logic [2:0]   uv128_mirror_wr_idx_i,
    input  logic [63:0]  uv128_mirror_wr_data_i,
    output logic         uv128_mirror_wr_ready_o,

    output logic [95:0]  uv128_free_mask_o,
    output logic [6:0]   uv128_free_count_o,
    output logic [95:0]  uv128_prf_ready_mask_o,
    output logic [7:0]   uv128_ckpt_valid_o,
    output logic [447:0] uv128_spec_rat_o,
    output logic [447:0] uv128_cmt_rat_o,
    output logic         uv128_h0_eq_h1_o,
    output logic [31:0]  uv128_h1_diff_o,
    output logic [127:0] uv128_h1_rd0_rsp_data_o,
    output logic [127:0] uv128_h1_rd1_rsp_data_o,

    // =========================================================================
    // 2. UVRF 256-bit Lockstep (H0 behavioral vs H1 ICS55 2x64x128 hard SRAM)
    // =========================================================================
    input  logic         uv256_overlay_i,
    input  logic [3:0]   uv256_alloc_req_i,
    input  logic [19:0]  uv256_alloc_arch_i,
    input  logic [3:0]   uv256_alloc_is_vec_i,
    input  logic [3:0]   uv256_alloc_is_ext_mirror_i,
    input  logic [7:0]   uv256_alloc_upper_mode_i,
    output logic         uv256_alloc_ready_o,
    output logic [3:0]   uv256_alloc_accepted_o,
    output logic [27:0]  uv256_alloc_new_ptag_o,
    output logic [27:0]  uv256_alloc_old_ptag_o,
    output logic [3:0]   uv256_alloc_needs_old_o,
    output logic [23:0]  uv256_alloc_uv_idx_o,

    input  logic [59:0]  uv256_rs_arch_i,
    input  logic [11:0]  uv256_rs_is_vec_i,
    input  logic [11:0]  uv256_rs_is_ext_mirror_i,
    output logic [83:0]  uv256_rs_ptag_o,
    output logic [11:0]  uv256_rs_ready_o,
    output logic [11:0]  uv256_rs_bypass_o,

    input  logic         uv256_ckpt_save_i,
    input  logic [2:0]   uv256_ckpt_save_id_i,
    input  logic         uv256_ckpt_save_at_lane_en_i,
    input  logic [1:0]   uv256_ckpt_save_lane_i,
    input  logic         uv256_ckpt_restore_i,
    input  logic [2:0]   uv256_ckpt_restore_id_i,
    input  logic [7:0]   uv256_ckpt_release_mask_i,
    input  logic         uv256_flush_i,

    input  logic [3:0]   uv256_commit_valid_i,
    input  logic [19:0]  uv256_commit_arch_i,
    input  logic [3:0]   uv256_commit_is_vec_i,
    input  logic [3:0]   uv256_commit_is_ext_mirror_i,
    input  logic [27:0]  uv256_commit_ptag_i,
    output logic [3:0]   uv256_commit_accepted_o,
    output logic         uv256_fs_dirty_o,
    output logic         uv256_vs_dirty_o,

    input  logic         uv256_rd0_valid_i,
    input  logic [6:0]   uv256_rd0_tag_i,
    output logic         uv256_rd0_ready_o,
    output logic         uv256_rd0_rsp_valid_o,
    output logic [255:0] uv256_rd0_rsp_data_o,

    input  logic         uv256_rd1_valid_i,
    input  logic [6:0]   uv256_rd1_tag_i,
    output logic         uv256_rd1_ready_o,
    output logic         uv256_rd1_rsp_valid_o,
    output logic [255:0] uv256_rd1_rsp_data_o,

    input  logic         uv256_mirror_rd_valid_i,
    input  logic [2:0]   uv256_mirror_rd_idx_i,
    output logic         uv256_mirror_rd_ready_o,
    output logic         uv256_mirror_rd_rsp_valid_o,
    output logic [63:0]  uv256_mirror_rd_rsp_data_o,

    input  logic         uv256_wb0_valid_i,
    input  logic [6:0]   uv256_wb0_tag_i,
    input  logic [6:0]   uv256_wb0_old_tag_i,
    input  logic [255:0] uv256_wb0_data_i,
    input  logic [1:0]   uv256_wb0_upper_mode_i,
    input  logic [1:0]   uv256_wb0_width_i,
    input  logic         uv256_wb0_old_data_valid_i,
    input  logic [255:0] uv256_wb0_old_data_i,
    output logic         uv256_wb0_ready_o,

    input  logic         uv256_wb1_valid_i,
    input  logic [6:0]   uv256_wb1_tag_i,
    input  logic [6:0]   uv256_wb1_old_tag_i,
    input  logic [255:0] uv256_wb1_data_i,
    input  logic [1:0]   uv256_wb1_upper_mode_i,
    input  logic [1:0]   uv256_wb1_width_i,
    input  logic         uv256_wb1_old_data_valid_i,
    input  logic [255:0] uv256_wb1_old_data_i,
    output logic         uv256_wb1_ready_o,

    input  logic         uv256_mirror_wr_valid_i,
    input  logic [2:0]   uv256_mirror_wr_idx_i,
    input  logic [63:0]  uv256_mirror_wr_data_i,
    output logic         uv256_mirror_wr_ready_o,

    output logic [95:0]  uv256_free_mask_o,
    output logic [6:0]   uv256_free_count_o,
    output logic [95:0]  uv256_prf_ready_mask_o,
    output logic [7:0]   uv256_ckpt_valid_o,
    output logic [447:0] uv256_spec_rat_o,
    output logic [447:0] uv256_cmt_rat_o,
    output logic         uv256_h0_eq_h1_o,

    // =========================================================================
    // 3. 48-RAT `mosaic_rename` (LANES=8, COMMIT_LANES=8, PIPE_RENAME=1,
    //    DUAL_DST_MODE=1, NUM_BR_CKPT=8, EXT_ARCH_REGS=16)
    // =========================================================================
    input  logic         ren_s1_fire_i,
    input  logic         ren_s2_ready_i,
    input  logic [7:0]   ren_alloc_req_i,
    input  logic [47:0]  ren_alloc_rd6_i,     // 8 x 6-bit (bit[5] = ext, [4:0] = rd)
    input  logic [7:0]   ren_alloc_is_fp_i,
    input  logic [7:0]   ren_alloc_zero_i,
    input  logic [7:0]   ren_alloc_mv_en_i,
    input  logic [47:0]  ren_alloc_mv_src6_i, // 8 x 6-bit (bit[5] = ext, [4:0] = src)
    output logic [7:0]   ren_alloc_accepted_o,
    output logic [7:0]   ren_alloc_exhausted_o,
    output logic [7:0]   ren_alloc_is_x0_o,
    output logic [7:0]   ren_alloc_new_valid_o,
    output logic [63:0]  ren_alloc_new_tag_o, // 8 x 8-bit
    output logic [63:0]  ren_alloc_new_gen_o, // 8 x 8-bit

    input  logic [143:0] ren_rs_addr6_i,      // 24 x 6-bit
    input  logic [23:0]  ren_rs_is_fp_i,
    output logic [23:0]  ren_rs_is_x0_o,
    output logic [23:0]  ren_rs_ready_o,
    output logic [23:0]  ren_rs_bypass_o,
    output logic [191:0] ren_rs_tag_o,        // 24 x 8-bit
    output logic [191:0] ren_rs_gen_o,        // 24 x 8-bit

    input  logic         ren_wb0_valid_i,
    input  logic [7:0]   ren_wb0_tag_i,
    input  logic [7:0]   ren_wb0_gen_i,
    output logic         ren_wb0_accepted_o,

    input  logic         ren_wb1_valid_i,
    input  logic [7:0]   ren_wb1_tag_i,
    input  logic [7:0]   ren_wb1_gen_i,
    output logic         ren_wb1_accepted_o,

    input  logic [7:0]   ren_commit_valid_i,
    input  logic [47:0]  ren_commit_rd6_i,    // 8 x 6-bit
    input  logic [7:0]   ren_commit_is_fp_i,
    input  logic [63:0]  ren_commit_tag_i,    // 8 x 8-bit
    input  logic [63:0]  ren_commit_gen_i,    // 8 x 8-bit
    output logic [7:0]   ren_commit_accepted_o,
    output logic [7:0]   ren_commit_x0_dropped_o,
    output logic [7:0]   ren_commit_ext_persist_v_o,
    output logic [23:0]  ren_commit_ext_persist_idx_o,
    output logic [63:0]  ren_commit_ext_persist_tag_o,

    input  logic [7:0]   ren_br_ckpt_take_i,
    input  logic [23:0]  ren_br_ckpt_id_i,    // 8 x 3-bit
    input  logic         ren_br_rec_valid_i,
    input  logic [2:0]   ren_br_rec_id_i,
    input  logic         ren_flush_restore_i,

    output logic [8:0]   ren_free_count_o,
    output logic [255:0] ren_dbg_free_mask_o,
    output logic [511:0] ren_dbg_spec_map_o,
    output logic [511:0] ren_dbg_cmt_map_o,
    output logic [255:0] ren_dbg_spec_map_ext_o,
    output logic [255:0] ren_dbg_cmt_map_ext_o,
    output logic [31:0]  o_ren_entries
);
    localparam int unsigned R_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
    localparam int unsigned R_TAG_W   = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
    localparam int unsigned R_BANK_W  = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
    localparam int unsigned R_MAP_W   = 2 * R_TAG_W;

    // -------------------------------------------------------------------------
    // 1. UVRF 128-bit H0 vs H1 Lockstep
    // -------------------------------------------------------------------------
    logic         u128_h1_alloc_ready;
    logic [3:0]   u128_h1_alloc_accepted;
    logic [27:0]  u128_h1_alloc_new_ptag;
    logic [27:0]  u128_h1_alloc_old_ptag;
    logic [3:0]   u128_h1_alloc_needs_old;
    logic [23:0]  u128_h1_alloc_uv_idx;
    logic [83:0]  u128_h1_rs_ptag;
    logic [11:0]  u128_h1_rs_ready;
    logic [11:0]  u128_h1_rs_bypass;
    logic [3:0]   u128_h1_commit_accepted;
    logic         u128_h1_fs_dirty;
    logic         u128_h1_vs_dirty;
    logic         u128_h1_rd0_ready;
    logic         u128_h1_rd0_rsp_valid;
    logic [127:0] u128_h1_rd0_rsp_data;
    logic         u128_h1_rd1_ready;
    logic         u128_h1_rd1_rsp_valid;
    logic [127:0] u128_h1_rd1_rsp_data;
    logic         u128_h1_mirror_rd_ready;
    logic         u128_h1_mirror_rd_rsp_valid;
    logic [63:0]  u128_h1_mirror_rd_rsp_data;
    logic         u128_h1_wb0_ready;
    logic         u128_h1_wb1_ready;
    logic         u128_h1_mirror_wr_ready;
    logic [95:0]  u128_h1_free_mask;
    logic [6:0]   u128_h1_free_count;
    logic [95:0]  u128_h1_prf_ready_mask;
    logic [7:0]   u128_h1_ckpt_valid;
    logic [447:0] u128_h1_spec_rat;
    logic [447:0] u128_h1_cmt_rat;

    mosaic_uvrf #(
        .ENTRIES             (96),
        .UVRF_W              (128),
        .LANES               (4),
        .COMMIT_LANES        (4),
        .NUM_BR_CKPT         (8),
        .ARCH_HALF           (32),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_uv128_h0 (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .overlay_fp_vec_i       (uv128_overlay_i),
        .alloc_req_i            (uv128_alloc_req_i),
        .alloc_arch_i           (uv128_alloc_arch_i),
        .alloc_is_vec_i         (uv128_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv128_alloc_is_ext_mirror_i),
        .alloc_upper_mode_i     (uv128_alloc_upper_mode_i),
        .alloc_ready_o          (uv128_alloc_ready_o),
        .alloc_accepted_o       (uv128_alloc_accepted_o),
        .alloc_new_ptag_o       (uv128_alloc_new_ptag_o),
        .alloc_old_ptag_o       (uv128_alloc_old_ptag_o),
        .alloc_needs_old_o      (uv128_alloc_needs_old_o),
        .alloc_uv_idx_o         (uv128_alloc_uv_idx_o),
        .rs_arch_i              (uv128_rs_arch_i),
        .rs_is_vec_i            (uv128_rs_is_vec_i),
        .rs_is_ext_mirror_i     (uv128_rs_is_ext_mirror_i),
        .rs_ptag_o              (uv128_rs_ptag_o),
        .rs_ready_o             (uv128_rs_ready_o),
        .rs_bypass_o            (uv128_rs_bypass_o),
        .ckpt_save_i            (uv128_ckpt_save_i),
        .ckpt_save_id_i         (uv128_ckpt_save_id_i),
        .ckpt_save_at_lane_en_i (uv128_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (uv128_ckpt_save_lane_i),
        .ckpt_restore_i         (uv128_ckpt_restore_i),
        .ckpt_restore_id_i      (uv128_ckpt_restore_id_i),
        .ckpt_release_mask_i    (uv128_ckpt_release_mask_i),
        .flush_i                (uv128_flush_i),
        .commit_valid_i         (uv128_commit_valid_i),
        .commit_arch_i          (uv128_commit_arch_i),
        .commit_is_vec_i        (uv128_commit_is_vec_i),
        .commit_is_ext_mirror_i (uv128_commit_is_ext_mirror_i),
        .commit_ptag_i          (uv128_commit_ptag_i),
        .commit_accepted_o      (uv128_commit_accepted_o),
        .fs_dirty_o             (uv128_fs_dirty_o),
        .vs_dirty_o             (uv128_vs_dirty_o),
        .rd0_valid_i            (uv128_rd0_valid_i),
        .rd0_tag_i              (uv128_rd0_tag_i),
        .rd0_ready_o            (uv128_rd0_ready_o),
        .rd0_rsp_valid_o        (uv128_rd0_rsp_valid_o),
        .rd0_rsp_data_o         (uv128_rd0_rsp_data_o),
        .rd1_valid_i            (uv128_rd1_valid_i),
        .rd1_tag_i              (uv128_rd1_tag_i),
        .rd1_ready_o            (uv128_rd1_ready_o),
        .rd1_rsp_valid_o        (uv128_rd1_rsp_valid_o),
        .rd1_rsp_data_o         (uv128_rd1_rsp_data_o),
        .mirror_rd_valid_i      (uv128_mirror_rd_valid_i),
        .mirror_rd_idx_i        (uv128_mirror_rd_idx_i),
        .mirror_rd_ready_o      (uv128_mirror_rd_ready_o),
        .mirror_rd_rsp_valid_o  (uv128_mirror_rd_rsp_valid_o),
        .mirror_rd_rsp_data_o   (uv128_mirror_rd_rsp_data_o),
        .wb0_valid_i            (uv128_wb0_valid_i),
        .wb0_tag_i              (uv128_wb0_tag_i),
        .wb0_old_tag_i          (uv128_wb0_old_tag_i),
        .wb0_data_i             (uv128_wb0_data_i),
        .wb0_upper_mode_i       (uv128_wb0_upper_mode_i),
        .wb0_width_i            (uv128_wb0_width_i),
        .wb0_old_data_valid_i   (uv128_wb0_old_data_valid_i),
        .wb0_old_data_i         (uv128_wb0_old_data_i),
        .wb0_ready_o            (uv128_wb0_ready_o),
        .wb1_valid_i            (uv128_wb1_valid_i),
        .wb1_tag_i              (uv128_wb1_tag_i),
        .wb1_old_tag_i          (uv128_wb1_old_tag_i),
        .wb1_data_i             (uv128_wb1_data_i),
        .wb1_upper_mode_i       (uv128_wb1_upper_mode_i),
        .wb1_width_i            (uv128_wb1_width_i),
        .wb1_old_data_valid_i   (uv128_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv128_wb1_old_data_i),
        .wb1_ready_o            (uv128_wb1_ready_o),
        .mirror_wr_valid_i      (uv128_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv128_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv128_mirror_wr_data_i),
        .mirror_wr_ready_o      (uv128_mirror_wr_ready_o),
        .free_mask_o            (uv128_free_mask_o),
        .free_count_o           (uv128_free_count_o),
        .prf_ready_mask_o       (uv128_prf_ready_mask_o),
        .ckpt_valid_o           (uv128_ckpt_valid_o),
        .spec_rat_o             (uv128_spec_rat_o),
        .cmt_rat_o              (uv128_cmt_rat_o)
    );

    mosaic_uvrf #(
        .ENTRIES             (96),
        .UVRF_W              (128),
        .LANES               (4),
        .COMMIT_LANES        (4),
        .NUM_BR_CKPT         (8),
        .ARCH_HALF           (32),
        .USE_ICS55_HARD_SRAM (1'b1)
    ) u_uv128_h1 (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .overlay_fp_vec_i       (uv128_overlay_i),
        .alloc_req_i            (uv128_alloc_req_i),
        .alloc_arch_i           (uv128_alloc_arch_i),
        .alloc_is_vec_i         (uv128_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv128_alloc_is_ext_mirror_i),
        .alloc_upper_mode_i     (uv128_alloc_upper_mode_i),
        .alloc_ready_o          (u128_h1_alloc_ready),
        .alloc_accepted_o       (u128_h1_alloc_accepted),
        .alloc_new_ptag_o       (u128_h1_alloc_new_ptag),
        .alloc_old_ptag_o       (u128_h1_alloc_old_ptag),
        .alloc_needs_old_o      (u128_h1_alloc_needs_old),
        .alloc_uv_idx_o         (u128_h1_alloc_uv_idx),
        .rs_arch_i              (uv128_rs_arch_i),
        .rs_is_vec_i            (uv128_rs_is_vec_i),
        .rs_is_ext_mirror_i     (uv128_rs_is_ext_mirror_i),
        .rs_ptag_o              (u128_h1_rs_ptag),
        .rs_ready_o             (u128_h1_rs_ready),
        .rs_bypass_o            (u128_h1_rs_bypass),
        .ckpt_save_i            (uv128_ckpt_save_i),
        .ckpt_save_id_i         (uv128_ckpt_save_id_i),
        .ckpt_save_at_lane_en_i (uv128_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (uv128_ckpt_save_lane_i),
        .ckpt_restore_i         (uv128_ckpt_restore_i),
        .ckpt_restore_id_i      (uv128_ckpt_restore_id_i),
        .ckpt_release_mask_i    (uv128_ckpt_release_mask_i),
        .flush_i                (uv128_flush_i),
        .commit_valid_i         (uv128_commit_valid_i),
        .commit_arch_i          (uv128_commit_arch_i),
        .commit_is_vec_i        (uv128_commit_is_vec_i),
        .commit_is_ext_mirror_i (uv128_commit_is_ext_mirror_i),
        .commit_ptag_i          (uv128_commit_ptag_i),
        .commit_accepted_o      (u128_h1_commit_accepted),
        .fs_dirty_o             (u128_h1_fs_dirty),
        .vs_dirty_o             (u128_h1_vs_dirty),
        .rd0_valid_i            (uv128_rd0_valid_i),
        .rd0_tag_i              (uv128_rd0_tag_i),
        .rd0_ready_o            (u128_h1_rd0_ready),
        .rd0_rsp_valid_o        (u128_h1_rd0_rsp_valid),
        .rd0_rsp_data_o         (u128_h1_rd0_rsp_data),
        .rd1_valid_i            (uv128_rd1_valid_i),
        .rd1_tag_i              (uv128_rd1_tag_i),
        .rd1_ready_o            (u128_h1_rd1_ready),
        .rd1_rsp_valid_o        (u128_h1_rd1_rsp_valid),
        .rd1_rsp_data_o         (u128_h1_rd1_rsp_data),
        .mirror_rd_valid_i      (uv128_mirror_rd_valid_i),
        .mirror_rd_idx_i        (uv128_mirror_rd_idx_i),
        .mirror_rd_ready_o      (u128_h1_mirror_rd_ready),
        .mirror_rd_rsp_valid_o  (u128_h1_mirror_rd_rsp_valid),
        .mirror_rd_rsp_data_o   (u128_h1_mirror_rd_rsp_data),
        .wb0_valid_i            (uv128_wb0_valid_i),
        .wb0_tag_i              (uv128_wb0_tag_i),
        .wb0_old_tag_i          (uv128_wb0_old_tag_i),
        .wb0_data_i             (uv128_wb0_data_i),
        .wb0_upper_mode_i       (uv128_wb0_upper_mode_i),
        .wb0_width_i            (uv128_wb0_width_i),
        .wb0_old_data_valid_i   (uv128_wb0_old_data_valid_i),
        .wb0_old_data_i         (uv128_wb0_old_data_i),
        .wb0_ready_o            (u128_h1_wb0_ready),
        .wb1_valid_i            (uv128_wb1_valid_i),
        .wb1_tag_i              (uv128_wb1_tag_i),
        .wb1_old_tag_i          (uv128_wb1_old_tag_i),
        .wb1_data_i             (uv128_wb1_data_i),
        .wb1_upper_mode_i       (uv128_wb1_upper_mode_i),
        .wb1_width_i            (uv128_wb1_width_i),
        .wb1_old_data_valid_i   (uv128_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv128_wb1_old_data_i),
        .wb1_ready_o            (u128_h1_wb1_ready),
        .mirror_wr_valid_i      (uv128_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv128_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv128_mirror_wr_data_i),
        .mirror_wr_ready_o      (u128_h1_mirror_wr_ready),
        .free_mask_o            (u128_h1_free_mask),
        .free_count_o           (u128_h1_free_count),
        .prf_ready_mask_o       (u128_h1_prf_ready_mask),
        .ckpt_valid_o           (u128_h1_ckpt_valid),
        .spec_rat_o             (u128_h1_spec_rat),
        .cmt_rat_o              (u128_h1_cmt_rat)
    );

    assign uv128_h1_rd0_rsp_data_o = u128_h1_rd0_rsp_data;
    assign uv128_h1_rd1_rsp_data_o = u128_h1_rd1_rsp_data;
    assign uv128_h1_diff_o = {
        2'b00,
        (uv128_cmt_rat_o             !== u128_h1_cmt_rat),
        (uv128_spec_rat_o            !== u128_h1_spec_rat),
        (uv128_ckpt_valid_o          !== u128_h1_ckpt_valid),
        (uv128_prf_ready_mask_o      !== u128_h1_prf_ready_mask),
        (uv128_free_count_o          !== u128_h1_free_count),
        (uv128_free_mask_o           !== u128_h1_free_mask),
        (uv128_mirror_wr_ready_o     !== u128_h1_mirror_wr_ready),
        (uv128_wb1_ready_o           !== u128_h1_wb1_ready),
        (uv128_wb0_ready_o           !== u128_h1_wb0_ready),
        (uv128_mirror_rd_rsp_data_o  !== u128_h1_mirror_rd_rsp_data),
        (uv128_mirror_rd_rsp_valid_o !== u128_h1_mirror_rd_rsp_valid),
        (uv128_mirror_rd_ready_o     !== u128_h1_mirror_rd_ready),
        (uv128_rd1_rsp_data_o        !== u128_h1_rd1_rsp_data),
        (uv128_rd1_rsp_valid_o       !== u128_h1_rd1_rsp_valid),
        (uv128_rd1_ready_o           !== u128_h1_rd1_ready),
        (uv128_rd0_rsp_data_o        !== u128_h1_rd0_rsp_data),
        (uv128_rd0_rsp_valid_o       !== u128_h1_rd0_rsp_valid),
        (uv128_rd0_ready_o           !== u128_h1_rd0_ready),
        (uv128_vs_dirty_o            !== u128_h1_vs_dirty),
        (uv128_fs_dirty_o            !== u128_h1_fs_dirty),
        (uv128_commit_accepted_o     !== u128_h1_commit_accepted),
        (uv128_rs_bypass_o           !== u128_h1_rs_bypass),
        (uv128_rs_ready_o            !== u128_h1_rs_ready),
        (uv128_rs_ptag_o             !== u128_h1_rs_ptag),
        (uv128_alloc_uv_idx_o        !== u128_h1_alloc_uv_idx),
        (uv128_alloc_needs_old_o     !== u128_h1_alloc_needs_old),
        (uv128_alloc_old_ptag_o      !== u128_h1_alloc_old_ptag),
        (uv128_alloc_new_ptag_o      !== u128_h1_alloc_new_ptag),
        (uv128_alloc_accepted_o      !== u128_h1_alloc_accepted),
        (uv128_alloc_ready_o         !== u128_h1_alloc_ready)
    };
    assign uv128_h0_eq_h1_o = (uv128_h1_diff_o == 32'd0);

    // -------------------------------------------------------------------------
    // 2. UVRF 256-bit H0 vs H1 Lockstep
    // -------------------------------------------------------------------------
    logic         u256_h1_alloc_ready;
    logic [3:0]   u256_h1_alloc_accepted;
    logic [27:0]  u256_h1_alloc_new_ptag;
    logic [27:0]  u256_h1_alloc_old_ptag;
    logic [3:0]   u256_h1_alloc_needs_old;
    logic [23:0]  u256_h1_alloc_uv_idx;
    logic [83:0]  u256_h1_rs_ptag;
    logic [11:0]  u256_h1_rs_ready;
    logic [11:0]  u256_h1_rs_bypass;
    logic [3:0]   u256_h1_commit_accepted;
    logic         u256_h1_fs_dirty;
    logic         u256_h1_vs_dirty;
    logic         u256_h1_rd0_ready;
    logic         u256_h1_rd0_rsp_valid;
    logic [255:0] u256_h1_rd0_rsp_data;
    logic         u256_h1_rd1_ready;
    logic         u256_h1_rd1_rsp_valid;
    logic [255:0] u256_h1_rd1_rsp_data;
    logic         u256_h1_mirror_rd_ready;
    logic         u256_h1_mirror_rd_rsp_valid;
    logic [63:0]  u256_h1_mirror_rd_rsp_data;
    logic         u256_h1_wb0_ready;
    logic         u256_h1_wb1_ready;
    logic         u256_h1_mirror_wr_ready;
    logic [95:0]  u256_h1_free_mask;
    logic [6:0]   u256_h1_free_count;
    logic [95:0]  u256_h1_prf_ready_mask;
    logic [7:0]   u256_h1_ckpt_valid;
    logic [447:0] u256_h1_spec_rat;
    logic [447:0] u256_h1_cmt_rat;

    mosaic_uvrf #(
        .ENTRIES             (96),
        .UVRF_W              (256),
        .LANES               (4),
        .COMMIT_LANES        (4),
        .NUM_BR_CKPT         (8),
        .ARCH_HALF           (32),
        .USE_ICS55_HARD_SRAM (1'b0)
    ) u_uv256_h0 (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .overlay_fp_vec_i       (uv256_overlay_i),
        .alloc_req_i            (uv256_alloc_req_i),
        .alloc_arch_i           (uv256_alloc_arch_i),
        .alloc_is_vec_i         (uv256_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv256_alloc_is_ext_mirror_i),
        .alloc_upper_mode_i     (uv256_alloc_upper_mode_i),
        .alloc_ready_o          (uv256_alloc_ready_o),
        .alloc_accepted_o       (uv256_alloc_accepted_o),
        .alloc_new_ptag_o       (uv256_alloc_new_ptag_o),
        .alloc_old_ptag_o       (uv256_alloc_old_ptag_o),
        .alloc_needs_old_o      (uv256_alloc_needs_old_o),
        .alloc_uv_idx_o         (uv256_alloc_uv_idx_o),
        .rs_arch_i              (uv256_rs_arch_i),
        .rs_is_vec_i            (uv256_rs_is_vec_i),
        .rs_is_ext_mirror_i     (uv256_rs_is_ext_mirror_i),
        .rs_ptag_o              (uv256_rs_ptag_o),
        .rs_ready_o             (uv256_rs_ready_o),
        .rs_bypass_o            (uv256_rs_bypass_o),
        .ckpt_save_i            (uv256_ckpt_save_i),
        .ckpt_save_id_i         (uv256_ckpt_save_id_i),
        .ckpt_save_at_lane_en_i (uv256_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (uv256_ckpt_save_lane_i),
        .ckpt_restore_i         (uv256_ckpt_restore_i),
        .ckpt_restore_id_i      (uv256_ckpt_restore_id_i),
        .ckpt_release_mask_i    (uv256_ckpt_release_mask_i),
        .flush_i                (uv256_flush_i),
        .commit_valid_i         (uv256_commit_valid_i),
        .commit_arch_i          (uv256_commit_arch_i),
        .commit_is_vec_i        (uv256_commit_is_vec_i),
        .commit_is_ext_mirror_i (uv256_commit_is_ext_mirror_i),
        .commit_ptag_i          (uv256_commit_ptag_i),
        .commit_accepted_o      (uv256_commit_accepted_o),
        .fs_dirty_o             (uv256_fs_dirty_o),
        .vs_dirty_o             (uv256_vs_dirty_o),
        .rd0_valid_i            (uv256_rd0_valid_i),
        .rd0_tag_i              (uv256_rd0_tag_i),
        .rd0_ready_o            (uv256_rd0_ready_o),
        .rd0_rsp_valid_o        (uv256_rd0_rsp_valid_o),
        .rd0_rsp_data_o         (uv256_rd0_rsp_data_o),
        .rd1_valid_i            (uv256_rd1_valid_i),
        .rd1_tag_i              (uv256_rd1_tag_i),
        .rd1_ready_o            (uv256_rd1_ready_o),
        .rd1_rsp_valid_o        (uv256_rd1_rsp_valid_o),
        .rd1_rsp_data_o         (uv256_rd1_rsp_data_o),
        .mirror_rd_valid_i      (uv256_mirror_rd_valid_i),
        .mirror_rd_idx_i        (uv256_mirror_rd_idx_i),
        .mirror_rd_ready_o      (uv256_mirror_rd_ready_o),
        .mirror_rd_rsp_valid_o  (uv256_mirror_rd_rsp_valid_o),
        .mirror_rd_rsp_data_o   (uv256_mirror_rd_rsp_data_o),
        .wb0_valid_i            (uv256_wb0_valid_i),
        .wb0_tag_i              (uv256_wb0_tag_i),
        .wb0_old_tag_i          (uv256_wb0_old_tag_i),
        .wb0_data_i             (uv256_wb0_data_i),
        .wb0_upper_mode_i       (uv256_wb0_upper_mode_i),
        .wb0_width_i            (uv256_wb0_width_i),
        .wb0_old_data_valid_i   (uv256_wb0_old_data_valid_i),
        .wb0_old_data_i         (uv256_wb0_old_data_i),
        .wb0_ready_o            (uv256_wb0_ready_o),
        .wb1_valid_i            (uv256_wb1_valid_i),
        .wb1_tag_i              (uv256_wb1_tag_i),
        .wb1_old_tag_i          (uv256_wb1_old_tag_i),
        .wb1_data_i             (uv256_wb1_data_i),
        .wb1_upper_mode_i       (uv256_wb1_upper_mode_i),
        .wb1_width_i            (uv256_wb1_width_i),
        .wb1_old_data_valid_i   (uv256_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv256_wb1_old_data_i),
        .wb1_ready_o            (uv256_wb1_ready_o),
        .mirror_wr_valid_i      (uv256_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv256_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv256_mirror_wr_data_i),
        .mirror_wr_ready_o      (uv256_mirror_wr_ready_o),
        .free_mask_o            (uv256_free_mask_o),
        .free_count_o           (uv256_free_count_o),
        .prf_ready_mask_o       (uv256_prf_ready_mask_o),
        .ckpt_valid_o           (uv256_ckpt_valid_o),
        .spec_rat_o             (uv256_spec_rat_o),
        .cmt_rat_o              (uv256_cmt_rat_o)
    );

    mosaic_uvrf #(
        .ENTRIES             (96),
        .UVRF_W              (256),
        .LANES               (4),
        .COMMIT_LANES        (4),
        .NUM_BR_CKPT         (8),
        .ARCH_HALF           (32),
        .USE_ICS55_HARD_SRAM (1'b1)
    ) u_uv256_h1 (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .overlay_fp_vec_i       (uv256_overlay_i),
        .alloc_req_i            (uv256_alloc_req_i),
        .alloc_arch_i           (uv256_alloc_arch_i),
        .alloc_is_vec_i         (uv256_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv256_alloc_is_ext_mirror_i),
        .alloc_upper_mode_i     (uv256_alloc_upper_mode_i),
        .alloc_ready_o          (u256_h1_alloc_ready),
        .alloc_accepted_o       (u256_h1_alloc_accepted),
        .alloc_new_ptag_o       (u256_h1_alloc_new_ptag),
        .alloc_old_ptag_o       (u256_h1_alloc_old_ptag),
        .alloc_needs_old_o      (u256_h1_alloc_needs_old),
        .alloc_uv_idx_o         (u256_h1_alloc_uv_idx),
        .rs_arch_i              (uv256_rs_arch_i),
        .rs_is_vec_i            (uv256_rs_is_vec_i),
        .rs_is_ext_mirror_i     (uv256_rs_is_ext_mirror_i),
        .rs_ptag_o              (u256_h1_rs_ptag),
        .rs_ready_o             (u256_h1_rs_ready),
        .rs_bypass_o            (u256_h1_rs_bypass),
        .ckpt_save_i            (uv256_ckpt_save_i),
        .ckpt_save_id_i         (uv256_ckpt_save_id_i),
        .ckpt_save_at_lane_en_i (uv256_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (uv256_ckpt_save_lane_i),
        .ckpt_restore_i         (uv256_ckpt_restore_i),
        .ckpt_restore_id_i      (uv256_ckpt_restore_id_i),
        .ckpt_release_mask_i    (uv256_ckpt_release_mask_i),
        .flush_i                (uv256_flush_i),
        .commit_valid_i         (uv256_commit_valid_i),
        .commit_arch_i          (uv256_commit_arch_i),
        .commit_is_vec_i        (uv256_commit_is_vec_i),
        .commit_is_ext_mirror_i (uv256_commit_is_ext_mirror_i),
        .commit_ptag_i          (uv256_commit_ptag_i),
        .commit_accepted_o      (u256_h1_commit_accepted),
        .fs_dirty_o             (u256_h1_fs_dirty),
        .vs_dirty_o             (u256_h1_vs_dirty),
        .rd0_valid_i            (uv256_rd0_valid_i),
        .rd0_tag_i              (uv256_rd0_tag_i),
        .rd0_ready_o            (u256_h1_rd0_ready),
        .rd0_rsp_valid_o        (u256_h1_rd0_rsp_valid),
        .rd0_rsp_data_o         (u256_h1_rd0_rsp_data),
        .rd1_valid_i            (uv256_rd1_valid_i),
        .rd1_tag_i              (uv256_rd1_tag_i),
        .rd1_ready_o            (u256_h1_rd1_ready),
        .rd1_rsp_valid_o        (u256_h1_rd1_rsp_valid),
        .rd1_rsp_data_o         (u256_h1_rd1_rsp_data),
        .mirror_rd_valid_i      (uv256_mirror_rd_valid_i),
        .mirror_rd_idx_i        (uv256_mirror_rd_idx_i),
        .mirror_rd_ready_o      (u256_h1_mirror_rd_ready),
        .mirror_rd_rsp_valid_o  (u256_h1_mirror_rd_rsp_valid),
        .mirror_rd_rsp_data_o   (u256_h1_mirror_rd_rsp_data),
        .wb0_valid_i            (uv256_wb0_valid_i),
        .wb0_tag_i              (uv256_wb0_tag_i),
        .wb0_old_tag_i          (uv256_wb0_old_tag_i),
        .wb0_data_i             (uv256_wb0_data_i),
        .wb0_upper_mode_i       (uv256_wb0_upper_mode_i),
        .wb0_width_i            (uv256_wb0_width_i),
        .wb0_old_data_valid_i   (uv256_wb0_old_data_valid_i),
        .wb0_old_data_i         (uv256_wb0_old_data_i),
        .wb0_ready_o            (u256_h1_wb0_ready),
        .wb1_valid_i            (uv256_wb1_valid_i),
        .wb1_tag_i              (uv256_wb1_tag_i),
        .wb1_old_tag_i          (uv256_wb1_old_tag_i),
        .wb1_data_i             (uv256_wb1_data_i),
        .wb1_upper_mode_i       (uv256_wb1_upper_mode_i),
        .wb1_width_i            (uv256_wb1_width_i),
        .wb1_old_data_valid_i   (uv256_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv256_wb1_old_data_i),
        .wb1_ready_o            (u256_h1_wb1_ready),
        .mirror_wr_valid_i      (uv256_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv256_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv256_mirror_wr_data_i),
        .mirror_wr_ready_o      (u256_h1_mirror_wr_ready),
        .free_mask_o            (u256_h1_free_mask),
        .free_count_o           (u256_h1_free_count),
        .prf_ready_mask_o       (u256_h1_prf_ready_mask),
        .ckpt_valid_o           (u256_h1_ckpt_valid),
        .spec_rat_o             (u256_h1_spec_rat),
        .cmt_rat_o              (u256_h1_cmt_rat)
    );

    assign uv256_h0_eq_h1_o =
        (uv256_alloc_ready_o         === u256_h1_alloc_ready) &&
        (uv256_alloc_accepted_o      === u256_h1_alloc_accepted) &&
        (uv256_alloc_new_ptag_o      === u256_h1_alloc_new_ptag) &&
        (uv256_alloc_old_ptag_o      === u256_h1_alloc_old_ptag) &&
        (uv256_alloc_needs_old_o     === u256_h1_alloc_needs_old) &&
        (uv256_alloc_uv_idx_o        === u256_h1_alloc_uv_idx) &&
        (uv256_rs_ptag_o             === u256_h1_rs_ptag) &&
        (uv256_rs_ready_o            === u256_h1_rs_ready) &&
        (uv256_rs_bypass_o           === u256_h1_rs_bypass) &&
        (uv256_commit_accepted_o     === u256_h1_commit_accepted) &&
        (uv256_fs_dirty_o            === u256_h1_fs_dirty) &&
        (uv256_vs_dirty_o            === u256_h1_vs_dirty) &&
        (uv256_rd0_ready_o           === u256_h1_rd0_ready) &&
        (uv256_rd0_rsp_valid_o       === u256_h1_rd0_rsp_valid) &&
        (uv256_rd0_rsp_data_o        === u256_h1_rd0_rsp_data) &&
        (uv256_rd1_ready_o           === u256_h1_rd1_ready) &&
        (uv256_rd1_rsp_valid_o       === u256_h1_rd1_rsp_valid) &&
        (uv256_rd1_rsp_data_o        === u256_h1_rd1_rsp_data) &&
        (uv256_mirror_rd_ready_o     === u256_h1_mirror_rd_ready) &&
        (uv256_mirror_rd_rsp_valid_o === u256_h1_mirror_rd_rsp_valid) &&
        (uv256_mirror_rd_rsp_data_o  === u256_h1_mirror_rd_rsp_data) &&
        (uv256_wb0_ready_o           === u256_h1_wb0_ready) &&
        (uv256_wb1_ready_o           === u256_h1_wb1_ready) &&
        (uv256_mirror_wr_ready_o     === u256_h1_mirror_wr_ready) &&
        (uv256_free_mask_o           === u256_h1_free_mask) &&
        (uv256_free_count_o          === u256_h1_free_count) &&
        (uv256_prf_ready_mask_o      === u256_h1_prf_ready_mask) &&
        (uv256_ckpt_valid_o          === u256_h1_ckpt_valid) &&
        (uv256_spec_rat_o            === u256_h1_spec_rat) &&
        (uv256_cmt_rat_o             === u256_h1_cmt_rat);

    // -------------------------------------------------------------------------
    // 3. 48-RAT `mosaic_rename` (EXT_ARCH_REGS=16, PIPE_RENAME=1, DUAL_DST=1)
    // -------------------------------------------------------------------------
    logic                  r_areq [0:7];
    logic [4:0]            r_ard  [0:7];
    logic [7:0]            r_ard_ext;
    logic                  r_afp  [0:7];
    logic [39:0]           r_mv_src5;
    logic [7:0]            r_mv_src_ext;
    logic [R_BANK_W-1:0]   r_abk  [0:7];
    logic                  r_aacc [0:7], r_aexh [0:7], r_asq [0:7], r_ax0 [0:7];
    logic                  r_anv  [0:7], r_aov  [0:7];
    logic [R_TAG_W-1:0]    r_ant  [0:7], r_ang  [0:7], r_aot [0:7], r_aog [0:7];

    logic [4:0]            r_rsa  [0:23];
    logic [23:0]           r_rsa_ext;
    logic                  r_rsfp [0:23];
    logic                  r_rsx0 [0:23], r_rsr [0:23], r_rsb [0:23];
    logic [R_TAG_W-1:0]    r_rst  [0:23], r_rsg [0:23];

    logic                  r_cv   [0:7], r_cfp [0:7], r_cacc [0:7], r_cx0 [0:7];
    logic [4:0]            r_crd  [0:7];
    logic [7:0]            r_crd_ext;
    logic [R_TAG_W-1:0]    r_ct   [0:7], r_cg  [0:7];

    logic [7:0]            r_ep_v;
    logic [7:0][2:0]       r_ep_idx;
    logic [7:0][R_TAG_W-1:0] r_ep_tag;

    logic [R_TAG_W:0]      r_fcnt;
    logic [R_ENTRIES-1:0]  r_dfree;
    logic [32*R_MAP_W-1:0] r_dspec, r_dcmt;
    logic [16*R_MAP_W-1:0] r_dspec_ext, r_dcmt_ext;

    for (genvar k = 0; k < 8; k = k + 1) begin : g_ren_lanes
        assign r_areq[k]             = ren_alloc_req_i[k];
        assign r_ard[k]              = ren_alloc_rd6_i[k*6 +: 5];
        assign r_ard_ext[k]          = ren_alloc_rd6_i[k*6 + 5];
        assign r_afp[k]              = ren_alloc_is_fp_i[k];
        assign r_mv_src5[k*5 +: 5]   = ren_alloc_mv_src6_i[k*6 +: 5];
        assign r_mv_src_ext[k]       = ren_alloc_mv_src6_i[k*6 + 5];
        assign r_abk[k]              = '0;

        assign ren_alloc_accepted_o[k]      = r_aacc[k];
        assign ren_alloc_exhausted_o[k]     = r_aexh[k];
        assign ren_alloc_is_x0_o[k]         = r_ax0[k];
        assign ren_alloc_new_valid_o[k]     = r_anv[k];
        assign ren_alloc_new_tag_o[k*8 +: 8] = {{(8-R_TAG_W){1'b0}}, r_ant[k]};
        assign ren_alloc_new_gen_o[k*8 +: 8] = {{(8-R_TAG_W){1'b0}}, r_ang[k]};

        assign r_cv[k]      = ren_commit_valid_i[k];
        assign r_crd[k]     = ren_commit_rd6_i[k*6 +: 5];
        assign r_crd_ext[k] = ren_commit_rd6_i[k*6 + 5];
        assign r_cfp[k]     = ren_commit_is_fp_i[k];
        assign r_ct[k]      = ren_commit_tag_i[k*8 +: R_TAG_W];
        assign r_cg[k]      = ren_commit_gen_i[k*8 +: R_TAG_W];

        assign ren_commit_accepted_o[k]            = r_cacc[k];
        assign ren_commit_x0_dropped_o[k]          = r_cx0[k];
        assign ren_commit_ext_persist_v_o[k]       = r_ep_v[k];
        assign ren_commit_ext_persist_idx_o[k*3 +: 3] = r_ep_idx[k];
        assign ren_commit_ext_persist_tag_o[k*8 +: 8] = {{(8-R_TAG_W){1'b0}}, r_ep_tag[k]};
    end

    for (genvar s = 0; s < 24; s = s + 1) begin : g_ren_rs
        assign r_rsa[s]            = ren_rs_addr6_i[s*6 +: 5];
        assign r_rsa_ext[s]        = ren_rs_addr6_i[s*6 + 5];
        assign r_rsfp[s]           = ren_rs_is_fp_i[s];
        assign ren_rs_is_x0_o[s]   = r_rsx0[s];
        assign ren_rs_ready_o[s]   = r_rsr[s];
        assign ren_rs_bypass_o[s]  = r_rsb[s];
        assign ren_rs_tag_o[s*8 +: 8] = {{(8-R_TAG_W){1'b0}}, r_rst[s]};
        assign ren_rs_gen_o[s*8 +: 8] = {{(8-R_TAG_W){1'b0}}, r_rsg[s]};
    end

    /* verilator lint_off PINCONNECTEMPTY */
    /* verilator lint_off UNUSEDSIGNAL */
    logic r_unused_asq, r_unused_aov;
    assign r_unused_asq = r_asq[0] | r_aov[0] | (|r_aot[0]) | (|r_aog[0]);
    /* verilator lint_on UNUSEDSIGNAL */

    mosaic_rename #(
        .LANES         (8),
        .COMMIT_LANES  (8),
        .EXTRA_WB      (0),
        .NUM_BR_CKPT   (8),
        .PIPE_RENAME   (1'b1),
        .DUAL_DST_MODE (1'b1),
        .EXT_ARCH_REGS (16)
    ) u_ren48 (
        .clk                      (clk_i),
        .rst                      (~rst_n_i),
        .s1_fire_i                (ren_s1_fire_i),
        .s2_ready_i               (ren_s2_ready_i),
        .alloc_req                (r_areq),
        .alloc_rd                 (r_ard),
        .alloc_is_fp              (r_afp),
        .alloc_accepted           (r_aacc),
        .alloc_exhausted          (r_aexh),
        .alloc_squashed           (r_asq),
        .alloc_is_x0              (r_ax0),
        .alloc_new_valid          (r_anv),
        .alloc_new_tag            (r_ant),
        .alloc_new_gen            (r_ang),
        .alloc_old_valid          (r_aov),
        .alloc_old_tag            (r_aot),
        .alloc_old_gen            (r_aog),
        .alloc_bias_en            (1'b0),
        .alloc_bias_bank          (r_abk),
        .alloc_zero_idiom_i       (ren_alloc_zero_i),
        .alloc_mv_en_i            (ren_alloc_mv_en_i),
        .alloc_mv_src_i           (r_mv_src5),
        .rs_addr                  (r_rsa),
        .rs_is_fp                 (r_rsfp),
        .rs_is_x0                 (r_rsx0),
        .rs_ready                 (r_rsr),
        .rs_bypass                (r_rsb),
        .rs_tag                   (r_rst),
        .rs_gen                   (r_rsg),
        .wb_valid                 (ren_wb0_valid_i),
        .wb_tag                   (ren_wb0_tag_i[R_TAG_W-1:0]),
        .wb_gen                   (ren_wb0_gen_i[R_TAG_W-1:0]),
        .wb_accepted              (ren_wb0_accepted_o),
        .wb_stale                 (),
        .wb_duplicate             (),
        .wb1_valid                (ren_wb1_valid_i),
        .wb1_tag                  (ren_wb1_tag_i[R_TAG_W-1:0]),
        .wb1_gen                  (ren_wb1_gen_i[R_TAG_W-1:0]),
        .wb1_accepted             (ren_wb1_accepted_o),
        .wb1_stale                (),
        .wb1_duplicate            (),
        .wbx_accepted             (),
        .wbx_stale                (),
        .wbx_duplicate            (),
        .free_valid               (1'b0),
        .free_tag                 ('0),
        .free_gen                 ('0),
        .free_accepted            (),
        .free_stale               (),
        .free_double              (),
        .commit_valid             (r_cv),
        .commit_rd                (r_crd),
        .commit_is_fp             (r_cfp),
        .commit_tag               (r_ct),
        .commit_gen               (r_cg),
        .commit_accepted          (r_cacc),
        .commit_x0_dropped        (r_cx0),
        .ckpt_valid               (1'b0),
        .squash                   (1'b0),
        .flush_restore            (ren_flush_restore_i),
        .br_ckpt_take_i           (ren_br_ckpt_take_i),
        .br_ckpt_id_i             (ren_br_ckpt_id_i),
        .br_rec_valid_i           (ren_br_rec_valid_i),
        .br_rec_id_i              (ren_br_rec_id_i),
        .squash_accepted          (),
        .squash_underflow         (),
        .squash_not_committed     (),
        .ckpt_committed           (),
        .journal_overflow         (),
        .free_count               (r_fcnt),
        .journal_free_count       (),
        .dbg_free_mask            (r_dfree),
        .dbg_gen_valid            (),
        .dbg_wb_done              (),
        .dbg_tag_gen              (),
        .dbg_spec_map             (r_dspec),
        .dbg_cmt_map              (r_dcmt),
        .dbg_spec_map_fp          (),
        .dbg_cmt_map_fp           (),
        .dbg_j_len                (),
        .alloc_rd_ext_i           (r_ard_ext),
        .alloc_mv_src_ext_i       (r_mv_src_ext),
        .rs_addr_ext_i            (r_rsa_ext),
        .commit_rd_ext_i          (r_crd_ext),
        .commit_ext_persist_v_o   (r_ep_v),
        .commit_ext_persist_idx_o (r_ep_idx),
        .commit_ext_persist_tag_o (r_ep_tag),
        .dbg_spec_map_ext         (r_dspec_ext),
        .dbg_cmt_map_ext          (r_dcmt_ext)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    assign ren_free_count_o       = {{(9-(R_TAG_W+1)){1'b0}}, r_fcnt};
    assign ren_dbg_free_mask_o    = {{(256-R_ENTRIES){1'b0}}, r_dfree};
    assign ren_dbg_spec_map_o     = r_dspec;
    assign ren_dbg_cmt_map_o      = r_dcmt;
    assign ren_dbg_spec_map_ext_o = r_dspec_ext;
    assign ren_dbg_cmt_map_ext_o  = r_dcmt_ext;
    assign o_ren_entries          = 32'(R_ENTRIES);

endmodule : tb_w4_v40_uvrf_top

`resetall
`default_nettype wire
