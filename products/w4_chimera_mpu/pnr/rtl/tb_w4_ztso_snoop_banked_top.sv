// ============================================================================
// tb_w4_ztso_snoop_banked_top.sv -- Side-by-side verification harness for
// 14-FO4 3-stage deeply-pipelined 4-bank `w4_ztso_snoop_banked` vs canonical
// `rtl/core/mosaic_ztso_snoop` (`LQ_DEPTH = 16`, `ROB_W = 6`).
// ============================================================================

`default_nettype none

module tb_w4_ztso_snoop_banked_top (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        ztso_en_i,
    input  logic [5:0]  rob_head_i,
    input  logic        ld_exec_valid_i,
    input  logic [3:0]  ld_exec_lq_idx_i,
    input  logic [5:0]  ld_exec_rob_i,
    input  logic [63:0] ld_exec_pa_i,
    input  logic        ld_retire_valid_i,
    input  logic [3:0]  ld_retire_lq_idx_i,
    input  logic        ld_flush_valid_i,
    input  logic        ld_flush_all_i,
    input  logic [5:0]  ld_flush_rob_i,
    input  logic        snoop_inv_valid_i,
    input  logic        snoop_inv_all_i,
    input  logic [63:0] snoop_inv_pa_i,

    output logic        ref_replay_valid_o,
    output logic [5:0]  ref_replay_rob_o,
    output logic [3:0]  ref_replay_lq_idx_o,
    output logic        ref_snoop_busy_o,
    output logic [15:0] ref_tracked_valid_o,
    output logic [31:0] ref_replay_ctr_o,

    output logic        dut_replay_valid_o,
    output logic [5:0]  dut_replay_rob_o,
    output logic [3:0]  dut_replay_lq_idx_o,
    output logic        dut_snoop_busy_o,
    output logic [15:0] dut_tracked_valid_o,
    output logic [31:0] dut_replay_ctr_o
);

  mosaic_ztso_snoop #(
      .LQ_DEPTH    (16),
      .ROB_W       (6),
      .PA_W        (64),
      .CL_OFF_W    (6),
      .ROB_ENTRIES (64)
  ) u_ref (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .ztso_en_i            (ztso_en_i),
      .rob_head_i           (rob_head_i),
      .ld_exec_valid_i      (ld_exec_valid_i),
      .ld_exec_lq_idx_i     (ld_exec_lq_idx_i),
      .ld_exec_rob_i        (ld_exec_rob_i),
      .ld_exec_pa_i         (ld_exec_pa_i),
      .ld_retire_valid_i    (ld_retire_valid_i),
      .ld_retire_lq_idx_i   (ld_retire_lq_idx_i),
      .ld_flush_valid_i     (ld_flush_valid_i),
      .ld_flush_all_i       (ld_flush_all_i),
      .ld_flush_rob_i       (ld_flush_rob_i),
      .snoop_inv_valid_i    (snoop_inv_valid_i),
      .snoop_inv_all_i      (snoop_inv_all_i),
      .snoop_inv_pa_i       (snoop_inv_pa_i),
      .ztso_replay_valid_o  (ref_replay_valid_o),
      .ztso_replay_rob_o    (ref_replay_rob_o),
      .ztso_replay_lq_idx_o (ref_replay_lq_idx_o),
      .ztso_snoop_busy_o    (ref_snoop_busy_o),
      .tracked_valid_o      (ref_tracked_valid_o),
      .replay_ctr_o         (ref_replay_ctr_o)
  );

  w4_ztso_snoop_banked #(
      .LQ_DEPTH    (16),
      .N_BANKS     (4),
      .ROB_W       (6),
      .PA_W        (64),
      .CL_OFF_W    (6),
      .ROB_ENTRIES (64)
  ) u_dut (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .ztso_en_i            (ztso_en_i),
      .rob_head_i           (rob_head_i),
      .ld_exec_valid_i      (ld_exec_valid_i),
      .ld_exec_lq_idx_i     (ld_exec_lq_idx_i),
      .ld_exec_rob_i        (ld_exec_rob_i),
      .ld_exec_pa_i         (ld_exec_pa_i),
      .ld_retire_valid_i    (ld_retire_valid_i),
      .ld_retire_lq_idx_i   (ld_retire_lq_idx_i),
      .ld_flush_valid_i     (ld_flush_valid_i),
      .ld_flush_all_i       (ld_flush_all_i),
      .ld_flush_rob_i       (ld_flush_rob_i),
      .snoop_inv_valid_i    (snoop_inv_valid_i),
      .snoop_inv_all_i      (snoop_inv_all_i),
      .snoop_inv_pa_i       (snoop_inv_pa_i),
      .ztso_replay_valid_o  (dut_replay_valid_o),
      .ztso_replay_rob_o    (dut_replay_rob_o),
      .ztso_replay_lq_idx_o (dut_replay_lq_idx_o),
      .ztso_snoop_busy_o    (dut_snoop_busy_o),
      .tracked_valid_o      (dut_tracked_valid_o),
      .replay_ctr_o         (dut_replay_ctr_o)
  );

endmodule : tb_w4_ztso_snoop_banked_top

`default_nettype wire
