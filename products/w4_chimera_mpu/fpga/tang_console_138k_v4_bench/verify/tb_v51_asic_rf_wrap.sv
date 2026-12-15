// SPDX-License-Identifier: Apache-2.0
// Thin port-unpack wrapper for ASIC `mcu_id_rf_stage` 4-port cold-alias unit test.
`default_nettype none

module tb_v51_asic_rf_wrap (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        chim_guest_flush_i,

    // Slow 2-port read path
    input  logic        slow_rf_re_i,
    input  logic [3:0]  slow_rf_r1_bank_i,
    input  logic [4:0]  slow_rf_r1_i,
    input  logic [3:0]  slow_rf_r2_bank_i,
    input  logic [4:0]  slow_rf_r2_i,
    output logic        slow_rf_busy_o,
    output logic [63:0] rs1_val_o,
    output logic [63:0] rs2_val_o,

    // Guest-pipe 4-port read path (P0.rs1/rs2 + P1.rs1/rs2)
    input  logic        in_guest_pipe_i,
    input  logic        fe_pipe_valid_i,
    input  logic [31:0] fe_pipe_insn32_i,
    input  logic [3:0]  p0_r1_bank_i,
    input  logic [3:0]  p0_r2_bank_i,
    input  logic        fe_pipe_p1_valid_i,
    input  logic [31:0] fe_pipe_p1_insn32_i,
    input  logic [3:0]  p1_r1_bank_i,
    input  logic [3:0]  p1_r2_bank_i,
    output logic        fe_pipe_ready_o,
    output logic        np_id_lu_o,
    output logic [63:0] np_rs1_fwd_o,
    output logic [63:0] np_rs2_fwd_o,
    output logic [63:0] np_p1_rs1_fwd_o,
    output logic [63:0] np_p1_rs2_fwd_o,

    // Writeback W0 + W1
    input  logic        rf_wb_we_i,
    input  logic        rf_wb_host_preload_i,
    input  logic [3:0]  rf_wb_bank_i,
    input  logic [4:0]  rf_wb_addr_i,
    input  logic [63:0] rf_wb_data_i,
    input  logic        rf_wb_p1_we_i,
    input  logic [3:0]  rf_wb_p1_bank_i,
    input  logic [4:0]  rf_wb_p1_addr_i,
    input  logic [63:0] rf_wb_p1_data_i
);
  import mcu_core_pkg::*;

  fe_sideband_t sb0_c;
  fe_p1_sb_t    sb1_c;
  bpu_pred_t    zero_pred_c;

  always_comb begin
    sb0_c          = '0;
    sb0_c.r1_bank  = p0_r1_bank_i;
    sb0_c.r2_bank  = p0_r2_bank_i;
    sb0_c.rd_bank  = 4'd1;
    sb1_c          = '0;
    sb1_c.r1_bank  = p1_r1_bank_i;
    sb1_c.r2_bank  = p1_r2_bank_i;
    sb1_c.rd_bank  = 4'd1;
    zero_pred_c    = '0;
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic        id_v_w, id_from_guest_w, id_is_rvc_w, np_id_is_fast_w, np_id_drain_w, id_wr_nzcv_w;
  logic        id_acc_err_w, id_acc_err_hi_w;
  logic [3:0]  id_exc_cause_w;
  logic [63:0] id_pc_w, id_next_pc_w, np_rs1_nol0_w, np_rs2_nol0_w, amo_rd_val_w, vset_vt_w;
  logic [63:0] mbist_dout_w;
  logic [31:0] id_ir_w;
  logic [7:0]  id_tos_busy_w, vset_vl_w;
  logic        ex_r1_ld_w, ex_r2_ld_w, ex_r1_hi0_w;
  mosaic_pkg::decode_ctl_t np_dec_w, slow_dec_w;
  id_to_ex_t   id_to_ex_w;
  amo_dec_t    amo_dec_w;
  rvv_dec_t    rvv_dec_w;
  fp_dec_t     cur_fp_dec_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mcu_id_rf_stage #(.ASIC_PIPE_OPT(1'b0)) u_dut (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .in_npipe_i            (1'b0),
      .in_guest_pipe_i       (in_guest_pipe_i),
      .np_enter_i            (1'b0),
      .np_flush_id_i         (1'b0),
      .np_flush_ex_i         (1'b0),
      .np_flush_all_i        (1'b0),
      .np_stall_id_i         (np_id_lu_o),
      .np_stall_ex_i         (1'b0),
      .irq_take_i            (1'b0),
      .chim_guest_flush_i    (chim_guest_flush_i),
      .mstatus_fs_on_i       (1'b0),
      .frm_i                 (3'd0),
      .fp_busy_mask_i        (32'd0),
      .fp_wb_clr_mask_i      (32'd0),
      .ex_fp_wr_mask_i       (32'd0),
      .vpu_sca_lanes_ready_i (1'b1),
      .vpu_scad_ready_i      (1'b1),
      .nif_ready_i           (1'b0),
      .nif_pc_i              (64'd0),
      .nif_next_pc_i         (64'd0),
      .nif_word32_i          (32'h0000_0013),
      .nif_is_rvc_i          (1'b0),
      .nif_in_bram_i         (1'b0),
      .nif_acc_err_i         (1'b0),
      .nif_pred_i            (zero_pred_c),
      .nif_p1_valid_i        (1'b0),
      .nif_p1_word32_i       (32'h0000_0013),
      .nif_p1_is_rvc_i       (1'b0),
      .fe_pipe_valid_i       (fe_pipe_valid_i),
      .fe_pipe_pc_i          (64'd0),
      .fe_pipe_insn32_i      (fe_pipe_insn32_i),
      .fe_pipe_sb_i          (sb0_c),
      .fe_pipe_pred_i        (zero_pred_c),
      .fe_pipe_p1_valid_i    (fe_pipe_p1_valid_i),
      .fe_pipe_p1_insn32_i   (fe_pipe_p1_insn32_i),
      .fe_pipe_p1_sb_i       (sb1_c),
      .chim_linmem_base32_i  (32'd0),
      .fe_pipe_ready_o       (fe_pipe_ready_o),
      .id_v_o                (id_v_w),
      .id_from_guest_o       (id_from_guest_w),
      .id_pc_o               (id_pc_w),
      .id_next_pc_o          (id_next_pc_w),
      .id_ir_o               (id_ir_w),
      .id_is_rvc_o           (id_is_rvc_w),
      .id_acc_err_o          (id_acc_err_w),
      .id_acc_err_hi_o       (id_acc_err_hi_w),
      .id_exc_cause_o        (id_exc_cause_w),
      .np_dec_o              (np_dec_w),
      .np_id_is_fast_o       (np_id_is_fast_w),
      .np_id_lu_o            (np_id_lu_o),
      .np_id_drain_o         (np_id_drain_w),
      .id_to_ex_o            (id_to_ex_w),
      .id_wr_nzcv_o          (id_wr_nzcv_w),
      .id_tos_busy_mask_o    (id_tos_busy_w),
      .ex_v_i                (1'b0),
      .ex_from_guest_i       (1'b0),
      .ex_is_mul_i           (1'b0),
      .ex_mem_kind_i         (mosaic_pkg::MEM_NONE),
      .ex_r1_bank_i          (p0_r1_bank_i),
      .ex_r2_bank_i          (p0_r2_bank_i),
      .ex_rd_bank_i          (4'd0),
      .ex_rs1_i              (5'd1),
      .ex_rs2_i              (5'd1),
      .ex_rd_i               (5'd0),
      .ex_p1_r1_bank_i       (p1_r1_bank_i),
      .ex_p1_r2_bank_i       (p1_r2_bank_i),
      .ex_p1_rs1_i           (5'd1),
      .ex_p1_rs2_i           (5'd1),
      .mem_v_i               (1'b0),
      .mem_reg_wr_i          (1'b0),
      .mem_is_load_i         (1'b0),
      .mem_is_mul_i          (1'b0),
      .mem_rd_bank_i         (4'd0),
      .mem_rd_i              (5'd0),
      .mem_alu_res_i         (64'd0),
      .mem_fwd_data_i        (64'd0),
      .mem_ld_hi0_i          (1'b0),
      .mem_p1_v_i            (1'b0),
      .mem_p1_reg_wr_i       (1'b0),
      .mem_p1_rd_bank_i      (4'd0),
      .mem_p1_rd_i           (5'd0),
      .mem_p1_data_i         (64'd0),
      .wb_v_i                (1'b0),
      .wb_reg_wr_i           (1'b0),
      .wb_rd_bank_i          (4'd0),
      .wb_rd_i               (5'd0),
      .wb_data_i             (64'd0),
      .wb_p1_v_i             (1'b0),
      .wb_p1_reg_wr_i        (1'b0),
      .wb_p1_rd_bank_i       (4'd0),
      .wb_p1_rd_i            (5'd0),
      .wb_p1_data_i          (64'd0),
      .np_rs1_fwd_o          (np_rs1_fwd_o),
      .np_rs2_fwd_o          (np_rs2_fwd_o),
      .np_rs1_nol0_fwd_o     (np_rs1_nol0_w),
      .np_rs2_nol0_fwd_o     (np_rs2_nol0_w),
      .ex_rs1_from_mem_ld_o  (ex_r1_ld_w),
      .ex_rs2_from_mem_ld_o  (ex_r2_ld_w),
      .ex_rs1_hi0_o          (ex_r1_hi0_w),
      .np_p1_rs1_fwd_o       (np_p1_rs1_fwd_o),
      .np_p1_rs2_fwd_o       (np_p1_rs2_fwd_o),
      .slow_dec_word_i       (32'h0000_0013),
      .slow_dec_16_i         (1'b0),
      .slow_dec_o            (slow_dec_w),
      .slow_rf_re_i          (slow_rf_re_i),
      .slow_rf_r1_bank_i     (slow_rf_r1_bank_i),
      .slow_rf_r1_i          (slow_rf_r1_i),
      .slow_rf_r2_bank_i     (slow_rf_r2_bank_i),
      .slow_rf_r2_i          (slow_rf_r2_i),
      .slow_rf_busy_o        (slow_rf_busy_o),
      .rs1_val_o             (rs1_val_o),
      .rs2_val_o             (rs2_val_o),
      .amo_rd_val_o          (amo_rd_val_w),
      .amo_rd_idx_i          (5'd0),
      .rf_wb_we_i            (rf_wb_we_i),
      .rf_wb_host_preload_i  (rf_wb_host_preload_i),
      .rf_wb_bank_i          (rf_wb_bank_i),
      .rf_wb_addr_i          (rf_wb_addr_i),
      .rf_wb_data_i          (rf_wb_data_i),
      .rf_wb_p1_we_i         (rf_wb_p1_we_i),
      .rf_wb_p1_bank_i       (rf_wb_p1_bank_i),
      .rf_wb_p1_addr_i       (rf_wb_p1_addr_i),
      .rf_wb_p1_data_i       (rf_wb_p1_data_i),
      .cur_ir_i              (32'h0000_0013),
      .cur_is_rvc_i          (1'b0),
      .vtype_i               (64'd0),
      .vl_i                  (8'd0),
      .vstart_i              (7'd0),
      .amo_dec_o             (amo_dec_w),
      .rvv_dec_o             (rvv_dec_w),
      .cur_fp_dec_o          (cur_fp_dec_w),
      .vset_new_vtype_o      (vset_vt_w),
      .vset_new_vl_o         (vset_vl_w),
      .mbist_en_i            (1'b0),
      .mbist_we_i            (1'b0),
      .mbist_addr_i          (9'd0),
      .mbist_din_i           (64'd0),
      .mbist_dout_o          (mbist_dout_w)
  );
endmodule
`default_nettype wire
