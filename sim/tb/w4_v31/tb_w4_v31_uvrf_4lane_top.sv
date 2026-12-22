// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 Phase 3B -- Verilator Lockstep Top
//   1. `mosaic_uvrf` UVRF_W=128 lockstep H0 (`USE_ICS55_HARD_SRAM=0`) == H1 (`=1`)
//   2. `mosaic_uvrf` UVRF_W=256 lockstep H0 (`USE_ICS55_HARD_SRAM=0`) == H1 (`=1`)
//   Verifies asymmetric 4-lane slicing, 2-bit `hi_state`, 16-bit `FP80` narrow
//   bypass, `x87`/`MMX` physical aliasing, and zero-kernel-patch
//   `f0..f7 / f8..f9 / f16..f23` partition bit-exact against official
//   `ics55_ecos_sram_64x128_m4.v`.
// ============================================================================

`resetall
`default_nettype none

module tb_w4_v31_uvrf_4lane_top (
    input  logic         clk_i,
    input  logic         rst_n_i,

    // =========================================================================
    // 1. UVRF 128-bit Lockstep (H0 behavioral vs H1 2x ics55_ecos_sram_64x128_m4)
    // =========================================================================
    input  logic         uv128_overlay_i,
    input  logic         uv128_v31_part_en_i,
    input  logic [3:0]   uv128_alloc_req_i,
    input  logic [19:0]  uv128_alloc_arch_i,
    input  logic [3:0]   uv128_alloc_is_vec_i,
    input  logic [3:0]   uv128_alloc_is_ext_mirror_i,
    input  logic [3:0]   uv128_alloc_is_fp80_bank_i,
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
    input  logic [11:0]  uv128_rs_is_fp80_bank_i,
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
    input  logic [3:0]   uv128_commit_is_fp80_bank_i,
    input  logic [27:0]  uv128_commit_ptag_i,
    output logic [3:0]   uv128_commit_accepted_o,
    output logic         uv128_fs_dirty_o,
    output logic         uv128_vs_dirty_o,

    input  logic         uv128_rd0_valid_i,
    input  logic [6:0]   uv128_rd0_tag_i,
    output logic         uv128_rd0_ready_o,
    output logic         uv128_rd0_rsp_valid_o,
    output logic [127:0] uv128_rd0_rsp_data_o,
    output logic [15:0]  uv128_rd0_hi16_o,
    output logic [1:0]   uv128_rd0_hi_state_o,

    input  logic         uv128_rd1_valid_i,
    input  logic [6:0]   uv128_rd1_tag_i,
    output logic         uv128_rd1_ready_o,
    output logic         uv128_rd1_rsp_valid_o,
    output logic [127:0] uv128_rd1_rsp_data_o,
    output logic [15:0]  uv128_rd1_hi16_o,
    output logic [1:0]   uv128_rd1_hi_state_o,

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
    input  logic [15:0]  uv128_wb0_hi16_i,
    input  logic         uv128_wb0_is_fp80_i,
    input  logic         uv128_wb0_is_mmx_i,
    output logic         uv128_wb0_ready_o,

    input  logic         uv128_wb1_valid_i,
    input  logic [6:0]   uv128_wb1_tag_i,
    input  logic [6:0]   uv128_wb1_old_tag_i,
    input  logic [127:0] uv128_wb1_data_i,
    input  logic [1:0]   uv128_wb1_upper_mode_i,
    input  logic [1:0]   uv128_wb1_width_i,
    input  logic         uv128_wb1_old_data_valid_i,
    input  logic [127:0] uv128_wb1_old_data_i,
    input  logic [15:0]  uv128_wb1_hi16_i,
    input  logic         uv128_wb1_is_fp80_i,
    input  logic         uv128_wb1_is_mmx_i,
    output logic         uv128_wb1_ready_o,

    input  logic         uv128_mirror_wr_valid_i,
    input  logic [2:0]   uv128_mirror_wr_idx_i,
    input  logic [63:0]  uv128_mirror_wr_data_i,
    input  logic         uv128_mirror_wr_en_i,
    output logic         uv128_mirror_wr_ready_o,

    output logic [95:0]  uv128_free_mask_o,
    output logic [6:0]   uv128_free_count_o,
    output logic [95:0]  uv128_prf_ready_mask_o,
    output logic [7:0]   uv128_ckpt_valid_o,
    output logic [447:0] uv128_spec_rat_o,
    output logic [447:0] uv128_cmt_rat_o,
    output logic [127:0] uv128_st_hi16_arch_o,
    output logic         uv128_h0_eq_h1_o,
    output logic [31:0]  uv128_h1_diff_o,

    // =========================================================================
    // 2. UVRF 256-bit Lockstep (H0 behavioral vs H1 4x ics55_ecos_sram_64x128_m4)
    // =========================================================================
    input  logic         uv256_overlay_i,
    input  logic         uv256_v31_part_en_i,
    input  logic [3:0]   uv256_alloc_req_i,
    input  logic [19:0]  uv256_alloc_arch_i,
    input  logic [3:0]   uv256_alloc_is_vec_i,
    input  logic [3:0]   uv256_alloc_is_ext_mirror_i,
    input  logic [3:0]   uv256_alloc_is_fp80_bank_i,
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
    input  logic [11:0]  uv256_rs_is_fp80_bank_i,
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
    input  logic [3:0]   uv256_commit_is_fp80_bank_i,
    input  logic [27:0]  uv256_commit_ptag_i,
    output logic [3:0]   uv256_commit_accepted_o,
    output logic         uv256_fs_dirty_o,
    output logic         uv256_vs_dirty_o,

    input  logic         uv256_rd0_valid_i,
    input  logic [6:0]   uv256_rd0_tag_i,
    output logic         uv256_rd0_ready_o,
    output logic         uv256_rd0_rsp_valid_o,
    output logic [255:0] uv256_rd0_rsp_data_o,
    output logic [15:0]  uv256_rd0_hi16_o,
    output logic [1:0]   uv256_rd0_hi_state_o,

    input  logic         uv256_rd1_valid_i,
    input  logic [6:0]   uv256_rd1_tag_i,
    output logic         uv256_rd1_ready_o,
    output logic         uv256_rd1_rsp_valid_o,
    output logic [255:0] uv256_rd1_rsp_data_o,
    output logic [15:0]  uv256_rd1_hi16_o,
    output logic [1:0]   uv256_rd1_hi_state_o,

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
    input  logic [15:0]  uv256_wb0_hi16_i,
    input  logic         uv256_wb0_is_fp80_i,
    input  logic         uv256_wb0_is_mmx_i,
    output logic         uv256_wb0_ready_o,

    input  logic         uv256_wb1_valid_i,
    input  logic [6:0]   uv256_wb1_tag_i,
    input  logic [6:0]   uv256_wb1_old_tag_i,
    input  logic [255:0] uv256_wb1_data_i,
    input  logic [1:0]   uv256_wb1_upper_mode_i,
    input  logic [1:0]   uv256_wb1_width_i,
    input  logic         uv256_wb1_old_data_valid_i,
    input  logic [255:0] uv256_wb1_old_data_i,
    input  logic [15:0]  uv256_wb1_hi16_i,
    input  logic         uv256_wb1_is_fp80_i,
    input  logic         uv256_wb1_is_mmx_i,
    output logic         uv256_wb1_ready_o,

    input  logic         uv256_mirror_wr_valid_i,
    input  logic [2:0]   uv256_mirror_wr_idx_i,
    input  logic [63:0]  uv256_mirror_wr_data_i,
    input  logic         uv256_mirror_wr_en_i,
    output logic         uv256_mirror_wr_ready_o,

    output logic [95:0]  uv256_free_mask_o,
    output logic [6:0]   uv256_free_count_o,
    output logic [95:0]  uv256_prf_ready_mask_o,
    output logic [7:0]   uv256_ckpt_valid_o,
    output logic [447:0] uv256_spec_rat_o,
    output logic [447:0] uv256_cmt_rat_o,
    output logic [127:0] uv256_st_hi16_arch_o,
    output logic         uv256_h0_eq_h1_o,
    output logic [31:0]  uv256_h1_diff_o
);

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
    logic [15:0]  u128_h1_rd0_hi16;
    logic [1:0]   u128_h1_rd0_hi_state;
    logic         u128_h1_rd1_ready;
    logic         u128_h1_rd1_rsp_valid;
    logic [127:0] u128_h1_rd1_rsp_data;
    logic [15:0]  u128_h1_rd1_hi16;
    logic [1:0]   u128_h1_rd1_hi_state;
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
    logic [127:0] u128_h1_st_hi16_arch;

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
        .v31_partition_en_i     (uv128_v31_part_en_i),
        .alloc_req_i            (uv128_alloc_req_i),
        .alloc_arch_i           (uv128_alloc_arch_i),
        .alloc_is_vec_i         (uv128_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv128_alloc_is_ext_mirror_i),
        .alloc_is_fp80_bank_i   (uv128_alloc_is_fp80_bank_i),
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
        .rs_is_fp80_bank_i      (uv128_rs_is_fp80_bank_i),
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
        .commit_is_fp80_bank_i  (uv128_commit_is_fp80_bank_i),
        .commit_ptag_i          (uv128_commit_ptag_i),
        .commit_accepted_o      (uv128_commit_accepted_o),
        .fs_dirty_o             (uv128_fs_dirty_o),
        .vs_dirty_o             (uv128_vs_dirty_o),
        .rd0_valid_i            (uv128_rd0_valid_i),
        .rd0_tag_i              (uv128_rd0_tag_i),
        .rd0_ready_o            (uv128_rd0_ready_o),
        .rd0_rsp_valid_o        (uv128_rd0_rsp_valid_o),
        .rd0_rsp_data_o         (uv128_rd0_rsp_data_o),
        .rd0_hi16_o             (uv128_rd0_hi16_o),
        .rd0_hi_state_o         (uv128_rd0_hi_state_o),
        .rd1_valid_i            (uv128_rd1_valid_i),
        .rd1_tag_i              (uv128_rd1_tag_i),
        .rd1_ready_o            (uv128_rd1_ready_o),
        .rd1_rsp_valid_o        (uv128_rd1_rsp_valid_o),
        .rd1_rsp_data_o         (uv128_rd1_rsp_data_o),
        .rd1_hi16_o             (uv128_rd1_hi16_o),
        .rd1_hi_state_o         (uv128_rd1_hi_state_o),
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
        .wb0_hi16_i             (uv128_wb0_hi16_i),
        .wb0_is_fp80_i          (uv128_wb0_is_fp80_i),
        .wb0_is_mmx_i           (uv128_wb0_is_mmx_i),
        .wb0_ready_o            (uv128_wb0_ready_o),
        .wb1_valid_i            (uv128_wb1_valid_i),
        .wb1_tag_i              (uv128_wb1_tag_i),
        .wb1_old_tag_i          (uv128_wb1_old_tag_i),
        .wb1_data_i             (uv128_wb1_data_i),
        .wb1_upper_mode_i       (uv128_wb1_upper_mode_i),
        .wb1_width_i            (uv128_wb1_width_i),
        .wb1_old_data_valid_i   (uv128_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv128_wb1_old_data_i),
        .wb1_hi16_i             (uv128_wb1_hi16_i),
        .wb1_is_fp80_i          (uv128_wb1_is_fp80_i),
        .wb1_is_mmx_i           (uv128_wb1_is_mmx_i),
        .wb1_ready_o            (uv128_wb1_ready_o),
        .mirror_wr_valid_i      (uv128_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv128_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv128_mirror_wr_data_i),
        .mirror_wr_en_i         (uv128_mirror_wr_en_i),
        .mirror_wr_ready_o      (uv128_mirror_wr_ready_o),
        .free_mask_o            (uv128_free_mask_o),
        .free_count_o           (uv128_free_count_o),
        .prf_ready_mask_o       (uv128_prf_ready_mask_o),
        .ckpt_valid_o           (uv128_ckpt_valid_o),
        .spec_rat_o             (uv128_spec_rat_o),
        .cmt_rat_o              (uv128_cmt_rat_o),
        .st_hi16_arch_o         (uv128_st_hi16_arch_o)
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
        .v31_partition_en_i     (uv128_v31_part_en_i),
        .alloc_req_i            (uv128_alloc_req_i),
        .alloc_arch_i           (uv128_alloc_arch_i),
        .alloc_is_vec_i         (uv128_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv128_alloc_is_ext_mirror_i),
        .alloc_is_fp80_bank_i   (uv128_alloc_is_fp80_bank_i),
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
        .rs_is_fp80_bank_i      (uv128_rs_is_fp80_bank_i),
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
        .commit_is_fp80_bank_i  (uv128_commit_is_fp80_bank_i),
        .commit_ptag_i          (uv128_commit_ptag_i),
        .commit_accepted_o      (u128_h1_commit_accepted),
        .fs_dirty_o             (u128_h1_fs_dirty),
        .vs_dirty_o             (u128_h1_vs_dirty),
        .rd0_valid_i            (uv128_rd0_valid_i),
        .rd0_tag_i              (uv128_rd0_tag_i),
        .rd0_ready_o            (u128_h1_rd0_ready),
        .rd0_rsp_valid_o        (u128_h1_rd0_rsp_valid),
        .rd0_rsp_data_o         (u128_h1_rd0_rsp_data),
        .rd0_hi16_o             (u128_h1_rd0_hi16),
        .rd0_hi_state_o         (u128_h1_rd0_hi_state),
        .rd1_valid_i            (uv128_rd1_valid_i),
        .rd1_tag_i              (uv128_rd1_tag_i),
        .rd1_ready_o            (u128_h1_rd1_ready),
        .rd1_rsp_valid_o        (u128_h1_rd1_rsp_valid),
        .rd1_rsp_data_o         (u128_h1_rd1_rsp_data),
        .rd1_hi16_o             (u128_h1_rd1_hi16),
        .rd1_hi_state_o         (u128_h1_rd1_hi_state),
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
        .wb0_hi16_i             (uv128_wb0_hi16_i),
        .wb0_is_fp80_i          (uv128_wb0_is_fp80_i),
        .wb0_is_mmx_i           (uv128_wb0_is_mmx_i),
        .wb0_ready_o            (u128_h1_wb0_ready),
        .wb1_valid_i            (uv128_wb1_valid_i),
        .wb1_tag_i              (uv128_wb1_tag_i),
        .wb1_old_tag_i          (uv128_wb1_old_tag_i),
        .wb1_data_i             (uv128_wb1_data_i),
        .wb1_upper_mode_i       (uv128_wb1_upper_mode_i),
        .wb1_width_i            (uv128_wb1_width_i),
        .wb1_old_data_valid_i   (uv128_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv128_wb1_old_data_i),
        .wb1_hi16_i             (uv128_wb1_hi16_i),
        .wb1_is_fp80_i          (uv128_wb1_is_fp80_i),
        .wb1_is_mmx_i           (uv128_wb1_is_mmx_i),
        .wb1_ready_o            (u128_h1_wb1_ready),
        .mirror_wr_valid_i      (uv128_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv128_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv128_mirror_wr_data_i),
        .mirror_wr_en_i         (uv128_mirror_wr_en_i),
        .mirror_wr_ready_o      (u128_h1_mirror_wr_ready),
        .free_mask_o            (u128_h1_free_mask),
        .free_count_o           (u128_h1_free_count),
        .prf_ready_mask_o       (u128_h1_prf_ready_mask),
        .ckpt_valid_o           (u128_h1_ckpt_valid),
        .spec_rat_o             (u128_h1_spec_rat),
        .cmt_rat_o              (u128_h1_cmt_rat),
        .st_hi16_arch_o         (u128_h1_st_hi16_arch)
    );

    assign uv128_h1_diff_o = {
        (uv128_st_hi16_arch_o        !== u128_h1_st_hi16_arch),
        ((uv128_rd0_hi16_o           !== u128_h1_rd0_hi16) ||
         (uv128_rd0_hi_state_o       !== u128_h1_rd0_hi_state) ||
         (uv128_rd1_hi16_o           !== u128_h1_rd1_hi16) ||
         (uv128_rd1_hi_state_o       !== u128_h1_rd1_hi_state)),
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
    logic [15:0]  u256_h1_rd0_hi16;
    logic [1:0]   u256_h1_rd0_hi_state;
    logic         u256_h1_rd1_ready;
    logic         u256_h1_rd1_rsp_valid;
    logic [255:0] u256_h1_rd1_rsp_data;
    logic [15:0]  u256_h1_rd1_hi16;
    logic [1:0]   u256_h1_rd1_hi_state;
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
    logic [127:0] u256_h1_st_hi16_arch;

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
        .v31_partition_en_i     (uv256_v31_part_en_i),
        .alloc_req_i            (uv256_alloc_req_i),
        .alloc_arch_i           (uv256_alloc_arch_i),
        .alloc_is_vec_i         (uv256_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv256_alloc_is_ext_mirror_i),
        .alloc_is_fp80_bank_i   (uv256_alloc_is_fp80_bank_i),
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
        .rs_is_fp80_bank_i      (uv256_rs_is_fp80_bank_i),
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
        .commit_is_fp80_bank_i  (uv256_commit_is_fp80_bank_i),
        .commit_ptag_i          (uv256_commit_ptag_i),
        .commit_accepted_o      (uv256_commit_accepted_o),
        .fs_dirty_o             (uv256_fs_dirty_o),
        .vs_dirty_o             (uv256_vs_dirty_o),
        .rd0_valid_i            (uv256_rd0_valid_i),
        .rd0_tag_i              (uv256_rd0_tag_i),
        .rd0_ready_o            (uv256_rd0_ready_o),
        .rd0_rsp_valid_o        (uv256_rd0_rsp_valid_o),
        .rd0_rsp_data_o         (uv256_rd0_rsp_data_o),
        .rd0_hi16_o             (uv256_rd0_hi16_o),
        .rd0_hi_state_o         (uv256_rd0_hi_state_o),
        .rd1_valid_i            (uv256_rd1_valid_i),
        .rd1_tag_i              (uv256_rd1_tag_i),
        .rd1_ready_o            (uv256_rd1_ready_o),
        .rd1_rsp_valid_o        (uv256_rd1_rsp_valid_o),
        .rd1_rsp_data_o         (uv256_rd1_rsp_data_o),
        .rd1_hi16_o             (uv256_rd1_hi16_o),
        .rd1_hi_state_o         (uv256_rd1_hi_state_o),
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
        .wb0_hi16_i             (uv256_wb0_hi16_i),
        .wb0_is_fp80_i          (uv256_wb0_is_fp80_i),
        .wb0_is_mmx_i           (uv256_wb0_is_mmx_i),
        .wb0_ready_o            (uv256_wb0_ready_o),
        .wb1_valid_i            (uv256_wb1_valid_i),
        .wb1_tag_i              (uv256_wb1_tag_i),
        .wb1_old_tag_i          (uv256_wb1_old_tag_i),
        .wb1_data_i             (uv256_wb1_data_i),
        .wb1_upper_mode_i       (uv256_wb1_upper_mode_i),
        .wb1_width_i            (uv256_wb1_width_i),
        .wb1_old_data_valid_i   (uv256_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv256_wb1_old_data_i),
        .wb1_hi16_i             (uv256_wb1_hi16_i),
        .wb1_is_fp80_i          (uv256_wb1_is_fp80_i),
        .wb1_is_mmx_i           (uv256_wb1_is_mmx_i),
        .wb1_ready_o            (uv256_wb1_ready_o),
        .mirror_wr_valid_i      (uv256_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv256_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv256_mirror_wr_data_i),
        .mirror_wr_en_i         (uv256_mirror_wr_en_i),
        .mirror_wr_ready_o      (uv256_mirror_wr_ready_o),
        .free_mask_o            (uv256_free_mask_o),
        .free_count_o           (uv256_free_count_o),
        .prf_ready_mask_o       (uv256_prf_ready_mask_o),
        .ckpt_valid_o           (uv256_ckpt_valid_o),
        .spec_rat_o             (uv256_spec_rat_o),
        .cmt_rat_o              (uv256_cmt_rat_o),
        .st_hi16_arch_o         (uv256_st_hi16_arch_o)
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
        .v31_partition_en_i     (uv256_v31_part_en_i),
        .alloc_req_i            (uv256_alloc_req_i),
        .alloc_arch_i           (uv256_alloc_arch_i),
        .alloc_is_vec_i         (uv256_alloc_is_vec_i),
        .alloc_is_ext_mirror_i  (uv256_alloc_is_ext_mirror_i),
        .alloc_is_fp80_bank_i   (uv256_alloc_is_fp80_bank_i),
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
        .rs_is_fp80_bank_i      (uv256_rs_is_fp80_bank_i),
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
        .commit_is_fp80_bank_i  (uv256_commit_is_fp80_bank_i),
        .commit_ptag_i          (uv256_commit_ptag_i),
        .commit_accepted_o      (u256_h1_commit_accepted),
        .fs_dirty_o             (u256_h1_fs_dirty),
        .vs_dirty_o             (u256_h1_vs_dirty),
        .rd0_valid_i            (uv256_rd0_valid_i),
        .rd0_tag_i              (uv256_rd0_tag_i),
        .rd0_ready_o            (u256_h1_rd0_ready),
        .rd0_rsp_valid_o        (u256_h1_rd0_rsp_valid),
        .rd0_rsp_data_o         (u256_h1_rd0_rsp_data),
        .rd0_hi16_o             (u256_h1_rd0_hi16),
        .rd0_hi_state_o         (u256_h1_rd0_hi_state),
        .rd1_valid_i            (uv256_rd1_valid_i),
        .rd1_tag_i              (uv256_rd1_tag_i),
        .rd1_ready_o            (u256_h1_rd1_ready),
        .rd1_rsp_valid_o        (u256_h1_rd1_rsp_valid),
        .rd1_rsp_data_o         (u256_h1_rd1_rsp_data),
        .rd1_hi16_o             (u256_h1_rd1_hi16),
        .rd1_hi_state_o         (u256_h1_rd1_hi_state),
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
        .wb0_hi16_i             (uv256_wb0_hi16_i),
        .wb0_is_fp80_i          (uv256_wb0_is_fp80_i),
        .wb0_is_mmx_i           (uv256_wb0_is_mmx_i),
        .wb0_ready_o            (u256_h1_wb0_ready),
        .wb1_valid_i            (uv256_wb1_valid_i),
        .wb1_tag_i              (uv256_wb1_tag_i),
        .wb1_old_tag_i          (uv256_wb1_old_tag_i),
        .wb1_data_i             (uv256_wb1_data_i),
        .wb1_upper_mode_i       (uv256_wb1_upper_mode_i),
        .wb1_width_i            (uv256_wb1_width_i),
        .wb1_old_data_valid_i   (uv256_wb1_old_data_valid_i),
        .wb1_old_data_i         (uv256_wb1_old_data_i),
        .wb1_hi16_i             (uv256_wb1_hi16_i),
        .wb1_is_fp80_i          (uv256_wb1_is_fp80_i),
        .wb1_is_mmx_i           (uv256_wb1_is_mmx_i),
        .wb1_ready_o            (u256_h1_wb1_ready),
        .mirror_wr_valid_i      (uv256_mirror_wr_valid_i),
        .mirror_wr_idx_i        (uv256_mirror_wr_idx_i),
        .mirror_wr_data_i       (uv256_mirror_wr_data_i),
        .mirror_wr_en_i         (uv256_mirror_wr_en_i),
        .mirror_wr_ready_o      (u256_h1_mirror_wr_ready),
        .free_mask_o            (u256_h1_free_mask),
        .free_count_o           (u256_h1_free_count),
        .prf_ready_mask_o       (u256_h1_prf_ready_mask),
        .ckpt_valid_o           (u256_h1_ckpt_valid),
        .spec_rat_o             (u256_h1_spec_rat),
        .cmt_rat_o              (u256_h1_cmt_rat),
        .st_hi16_arch_o         (u256_h1_st_hi16_arch)
    );

    assign uv256_h1_diff_o = {
        (uv256_st_hi16_arch_o        !== u256_h1_st_hi16_arch),
        ((uv256_rd0_hi16_o           !== u256_h1_rd0_hi16) ||
         (uv256_rd0_hi_state_o       !== u256_h1_rd0_hi_state) ||
         (uv256_rd1_hi16_o           !== u256_h1_rd1_hi16) ||
         (uv256_rd1_hi_state_o       !== u256_h1_rd1_hi_state)),
        (uv256_cmt_rat_o             !== u256_h1_cmt_rat),
        (uv256_spec_rat_o            !== u256_h1_spec_rat),
        (uv256_ckpt_valid_o          !== u256_h1_ckpt_valid),
        (uv256_prf_ready_mask_o      !== u256_h1_prf_ready_mask),
        (uv256_free_count_o          !== u256_h1_free_count),
        (uv256_free_mask_o           !== u256_h1_free_mask),
        (uv256_mirror_wr_ready_o     !== u256_h1_mirror_wr_ready),
        (uv256_wb1_ready_o           !== u256_h1_wb1_ready),
        (uv256_wb0_ready_o           !== u256_h1_wb0_ready),
        (uv256_mirror_rd_rsp_data_o  !== u256_h1_mirror_rd_rsp_data),
        (uv256_mirror_rd_rsp_valid_o !== u256_h1_mirror_rd_rsp_valid),
        (uv256_mirror_rd_ready_o     !== u256_h1_mirror_rd_ready),
        (uv256_rd1_rsp_data_o        !== u256_h1_rd1_rsp_data),
        (uv256_rd1_rsp_valid_o       !== u256_h1_rd1_rsp_valid),
        (uv256_rd1_ready_o           !== u256_h1_rd1_ready),
        (uv256_rd0_rsp_data_o        !== u256_h1_rd0_rsp_data),
        (uv256_rd0_rsp_valid_o       !== u256_h1_rd0_rsp_valid),
        (uv256_rd0_ready_o           !== u256_h1_rd0_ready),
        (uv256_vs_dirty_o            !== u256_h1_vs_dirty),
        (uv256_fs_dirty_o            !== u256_h1_fs_dirty),
        (uv256_commit_accepted_o     !== u256_h1_commit_accepted),
        (uv256_rs_bypass_o           !== u256_h1_rs_bypass),
        (uv256_rs_ready_o            !== u256_h1_rs_ready),
        (uv256_rs_ptag_o             !== u256_h1_rs_ptag),
        (uv256_alloc_uv_idx_o        !== u256_h1_alloc_uv_idx),
        (uv256_alloc_needs_old_o     !== u256_h1_alloc_needs_old),
        (uv256_alloc_old_ptag_o      !== u256_h1_alloc_old_ptag),
        (uv256_alloc_new_ptag_o      !== u256_h1_alloc_new_ptag),
        (uv256_alloc_accepted_o      !== u256_h1_alloc_accepted),
        (uv256_alloc_ready_o         !== u256_h1_alloc_ready)
    };
    assign uv256_h0_eq_h1_o = (uv256_h1_diff_o == 32'd0);

`ifndef MOSAIC_UVRF_MUTANT_P3B_HISTATE_LEAK
    // P2-1 (EXP-3c) continuous runtime monitor: when scalar rd0 wins bank b on 256b H1
    // (no RMW on bank b), upper Slice-1 SRAM CEB[b] MUST stay 1'b1 (chip-disabled).
    always_ff @(posedge clk_i) begin : ff_p2_1_slice1_ceb_chk
        if (rst_n_i) begin
            if (u_uv256_h1.rd0_use_sram_c && (uv256_rd0_tag_i[0] == 1'b0) &&
                !(u_uv256_h1.rmw_rd_use_sram_c && (u_uv256_h1.rmw_rd_bank_c == 1'b0)) &&
                (u_uv256_h1.rd0_hi_state_c != 2'b10)) begin
                if (u_uv256_h1.g_uvrf_bank[0].g_hard_sram.g_slice[1].s_ceb_c !== 1'b1) begin
                    $fatal(1, "FATAL P2-1 (EXP-3c): Bank 0 Slice-1 CEB=0 on scalar rd0!");
                end
            end
            if (u_uv256_h1.rd0_use_sram_c && (uv256_rd0_tag_i[0] == 1'b1) &&
                !(u_uv256_h1.rmw_rd_use_sram_c && (u_uv256_h1.rmw_rd_bank_c == 1'b1)) &&
                (u_uv256_h1.rd0_hi_state_c != 2'b10)) begin
                if (u_uv256_h1.g_uvrf_bank[1].g_hard_sram.g_slice[1].s_ceb_c !== 1'b1) begin
                    $fatal(1, "FATAL P2-1 (EXP-3c): Bank 1 Slice-1 CEB=0 on scalar rd0!");
                end
            end
        end
    end
`endif

endmodule : tb_w4_v31_uvrf_4lane_top

`resetall
`default_nettype wire
