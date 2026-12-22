// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_chimera_mpu_smt_top.sv -- Optional 2-Thread Adaptive SMT Product Top
// (`W4-Chimera-MPU-SMT`, `SKU=W4_SMT`, `SMT_THREADS=2`, Wave 16A-3).
//
// Zero duplicated core RTL: wraps canonical `rtl/core/backend/mosaic_smt_core.sv`
// (two live full-RVA23S64 + H-extension + RVV 1.0 thread contexts `u_h0`,
// `u_h1` under `mosaic_personality_ctrl` SCALAR/SMT/BORROW/RVV switching and
// `mosaic_hart_borrow` isolation) with SKU identity/geometry lock, active-low
// 2-FF reset synchronization, and clean dual-hart memory + telemetry ports.
// ============================================================================

`ifndef W4_CHIMERA_MPU_SMT_TOP_SV_
`define W4_CHIMERA_MPU_SMT_TOP_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_smt_top #(
    parameter logic [63:0]                   HART0_RESET_PC  = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0]                   HART1_RESET_PC  = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter w4_chimera_mpu_pkg::w4_node_e  NODE            = w4_chimera_mpu_pkg::NODE_IHP_SG13G2,
    parameter int unsigned                   RST_SYNC_STAGES     = 2,
    parameter bit                            ENABLE_DUAL_FE_HOOK = 1'b0,
    localparam int unsigned XLEN             = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N          = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W         = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N            = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W          = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1)
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    output logic                          rst_sync_o,

    // Thread enables, core runtime & adaptive SMT personality controls
    input  logic [1:0]                    hart_en_i,
    input  logic                          cache_en_i,
    input  logic                          fab_dyn_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          adaptive_enable_i,
    input  logic [2:0]                    explicit_mode_i,

    // Hart 0 IMEM / DMEM
    output logic                          h0_imem_req_valid_o,
    input  logic                          h0_imem_req_ready_i,
    output logic [XLEN-1:0]               h0_imem_req_addr_o,
    output logic [2:0]                    h0_imem_req_size_o,
    output logic [REQ_ID_W-1:0]           h0_imem_req_id_o,
    output logic [EPOCH_W-1:0]            h0_imem_req_epoch_o,
    input  logic                          h0_imem_rsp_valid_i,
    output logic                          h0_imem_rsp_ready_o,
    input  logic [XLEN-1:0]               h0_imem_rsp_rdata_i,
    input  logic                          h0_imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           h0_imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            h0_imem_rsp_epoch_i,
    input  logic [2:0]                    h0_imem_rsp_len_i,

    output logic                          h0_dmem_req_valid_o,
    input  logic                          h0_dmem_req_ready_i,
    output logic                          h0_dmem_req_we_o,
    output logic [XLEN-1:0]               h0_dmem_req_addr_o,
    output logic [2:0]                    h0_dmem_req_size_o,
    output logic [7:0]                    h0_dmem_req_wstrb_o,
    output logic [XLEN-1:0]               h0_dmem_req_wdata_o,
    output logic                          h0_dmem_req_amo_o,
    output logic [3:0]                    h0_dmem_req_amo_op_o,
    output logic                          h0_dmem_req_aq_o,
    output logic                          h0_dmem_req_rl_o,
    input  logic                          h0_dmem_rsp_valid_i,
    output logic                          h0_dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               h0_dmem_rsp_rdata_i,
    input  logic                          h0_dmem_rsp_fault_i,

    // Hart 1 IMEM / DMEM
    output logic                          h1_imem_req_valid_o,
    input  logic                          h1_imem_req_ready_i,
    output logic [XLEN-1:0]               h1_imem_req_addr_o,
    output logic [2:0]                    h1_imem_req_size_o,
    output logic [REQ_ID_W-1:0]           h1_imem_req_id_o,
    output logic [EPOCH_W-1:0]            h1_imem_req_epoch_o,
    input  logic                          h1_imem_rsp_valid_i,
    output logic                          h1_imem_rsp_ready_o,
    input  logic [XLEN-1:0]               h1_imem_rsp_rdata_i,
    input  logic                          h1_imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           h1_imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            h1_imem_rsp_epoch_i,
    input  logic [2:0]                    h1_imem_rsp_len_i,

    output logic                          h1_dmem_req_valid_o,
    input  logic                          h1_dmem_req_ready_i,
    output logic                          h1_dmem_req_we_o,
    output logic [XLEN-1:0]               h1_dmem_req_addr_o,
    output logic [2:0]                    h1_dmem_req_size_o,
    output logic [7:0]                    h1_dmem_req_wstrb_o,
    output logic [XLEN-1:0]               h1_dmem_req_wdata_o,
    output logic                          h1_dmem_req_amo_o,
    output logic [3:0]                    h1_dmem_req_amo_op_o,
    output logic                          h1_dmem_req_aq_o,
    output logic                          h1_dmem_req_rl_o,
    input  logic                          h1_dmem_rsp_valid_i,
    output logic                          h1_dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               h1_dmem_rsp_rdata_i,
    input  logic                          h1_dmem_rsp_fault_i,

    // SKU Identity, SMT Geometry & Live Dual-Thread Telemetry
    output logic [31:0]                   product_id_o,
    output logic [2:0]                    product_sku_o,
    output logic [2:0]                    product_node_o,
    output logic [3:0]                    smt_threads_o,
    output logic                          geom_sku_match_o,
    output logic [2:0]                    pers_active_mode_o,
    output logic [15:0]                   pers_switch_count_o,
    output logic [31:0]                   h0_commit_ctr_o,
    output logic [31:0]                   h1_commit_ctr_o,
    output logic                          h0_trap_valid_o,
    output logic                          h1_trap_valid_o,
    output logic [XLEN-1:0]               h0_arch_pc_o,
    output logic [XLEN-1:0]               h1_arch_pc_o,
    // Wave 20A ARCH-P0-14 / ARCH-P1-04: Optional Dual-FE Co-Exec & Snoop hooks (default 0)
    input  logic                          h0_chimera_ztso_en_i  = 1'b0,
    input  logic                          h1_chimera_ztso_en_i  = 1'b0,
    input  logic                          h0_ext_write_valid_i  = 1'b0,
    input  logic [XLEN-1:0]               h0_ext_write_addr_i   = '0,
    input  logic [3:0]                    h0_ext_write_bytes_i  = 4'd0,
    input  logic                          h1_ext_write_valid_i  = 1'b0,
    input  logic [XLEN-1:0]               h1_ext_write_addr_i   = '0,
    input  logic [3:0]                    h1_ext_write_bytes_i  = 4'd0,
    input  logic [1:0]                    dual_fe_qos_mode_i    = 2'd0,
    input  logic                          dual_fe_coexec_en_i   = 1'b1
);

  localparam bit SMT_GEOM_MATCH =
      (mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH    == w4_chimera_mpu_pkg::W4_DECODE_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH    == w4_chimera_mpu_pkg::W4_RENAME_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH  == w4_chimera_mpu_pkg::W4_DISPATCH_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH    == w4_chimera_mpu_pkg::W4_RETIRE_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES     == w4_chimera_mpu_pkg::W4_ROB_ENTRIES) &&
      (mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES == w4_chimera_mpu_pkg::W4_N1_PRF_ENTRIES) &&
      (mosaic_cfg_pkg::MOSAIC_LSU_UNITS       == w4_chimera_mpu_pkg::W4_LSU_UNITS) &&
      (mosaic_cfg_pkg::MOSAIC_FP_UNITS        == w4_chimera_mpu_pkg::W4_N1_FPU_UNITS);

`ifdef W4_ENFORCE_SKU_GEOM
  generate
    if (!SMT_GEOM_MATCH) begin : gen_smt_geom_mismatch
      $error("w4_chimera_mpu_smt_top: elaborated mosaic_cfg_pkg geometry does not match W4_SMT");
    end
  endgenerate
`endif

  assign product_id_o     = w4_chimera_mpu_pkg::W4_PRODUCT_ID;
  assign product_sku_o    = w4_chimera_mpu_pkg::SKU_SMT;
  assign product_node_o   = NODE;
  assign smt_threads_o    = 4'd2;
  assign geom_sku_match_o = SMT_GEOM_MATCH;

  // 2-FF active-low reset synchronizer
  logic rst_sync_c;
  generate
    if (RST_SYNC_STAGES == 0) begin : gen_rst_bypass
      assign rst_sync_c = !rst_ni;
    end else begin : gen_rst_sync
      logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_sync
        if (!rst_ni) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
        else         rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
      end
      assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
    end
  endgenerate
  assign rst_sync_o = rst_sync_c;

  /* verilator lint_off PINCONNECTEMPTY */
  /* verilator lint_off PINMISSING */
  logic smt_h0_smc_inv_v_w, smt_h0_smc_inv_all_w;
  logic [63:0] smt_h0_smc_inv_addr_w;

  mosaic_smt_core #(
      .HART0_RESET_PC      (HART0_RESET_PC),
      .HART1_RESET_PC      (HART1_RESET_PC),
      .ENABLE_DUAL_FE_HOOK (ENABLE_DUAL_FE_HOOK)
  ) u_smt_core (
      .clk                  (clk_i),
      .rst                  (rst_sync_c),
      .hart_en_i            (hart_en_i),
      .fe_fast_fetch_en_i   (fe_fast_fetch_en_i),
      .fe_bpu_en_i          (fe_bpu_en_i),
      .fab_dyn_i            (fab_dyn_i),
      .cache_en_i           (cache_en_i),
      .adaptive_enable_i    (adaptive_enable_i),
      .explicit_mode_i      (explicit_mode_i),
      .pmu_scalar_crit_i    (8'd0),
      .pmu_smt_util_i       (8'd128),
      .pmu_vec_density_i    (8'd0),
      .pmu_cohort_match_i   (8'd0),
      .h0_imem_req_valid_o  (h0_imem_req_valid_o),
      .h0_imem_req_ready_i  (h0_imem_req_ready_i),
      .h0_imem_req_addr_o   (h0_imem_req_addr_o),
      .h0_imem_req_size_o   (h0_imem_req_size_o),
      .h0_imem_req_id_o     (h0_imem_req_id_o),
      .h0_imem_req_epoch_o  (h0_imem_req_epoch_o),
      .h0_imem_rsp_valid_i  (h0_imem_rsp_valid_i),
      .h0_imem_rsp_ready_o  (h0_imem_rsp_ready_o),
      .h0_imem_rsp_rdata_i  (h0_imem_rsp_rdata_i),
      .h0_imem_rsp_fault_i  (h0_imem_rsp_fault_i),
      .h0_imem_rsp_id_i     (h0_imem_rsp_id_i),
      .h0_imem_rsp_epoch_i  (h0_imem_rsp_epoch_i),
      .h0_imem_rsp_len_i    (h0_imem_rsp_len_i),
      .h0_dmem_req_valid_o  (h0_dmem_req_valid_o),
      .h0_dmem_req_ready_i  (h0_dmem_req_ready_i),
      .h0_dmem_req_we_o     (h0_dmem_req_we_o),
      .h0_dmem_req_addr_o   (h0_dmem_req_addr_o),
      .h0_dmem_req_size_o   (h0_dmem_req_size_o),
      .h0_dmem_req_wstrb_o  (h0_dmem_req_wstrb_o),
      .h0_dmem_req_wdata_o  (h0_dmem_req_wdata_o),
      .h0_dmem_req_amo_o    (h0_dmem_req_amo_o),
      .h0_dmem_req_amo_op_o (h0_dmem_req_amo_op_o),
      .h0_dmem_req_aq_o     (h0_dmem_req_aq_o),
      .h0_dmem_req_rl_o     (h0_dmem_req_rl_o),
      .h0_dmem_rsp_valid_i  (h0_dmem_rsp_valid_i),
      .h0_dmem_rsp_ready_o  (h0_dmem_rsp_ready_o),
      .h0_dmem_rsp_rdata_i  (h0_dmem_rsp_rdata_i),
      .h0_dmem_rsp_fault_i  (h0_dmem_rsp_fault_i),
      .h0_ext_write_valid_i (h0_ext_write_valid_i),
      .h0_ext_write_addr_i  (h0_ext_write_addr_i),
      .h0_ext_write_bytes_i (h0_ext_write_bytes_i),
      .h1_imem_req_valid_o  (h1_imem_req_valid_o),
      .h1_imem_req_ready_i  (h1_imem_req_ready_i),
      .h1_imem_req_addr_o   (h1_imem_req_addr_o),
      .h1_imem_req_size_o   (h1_imem_req_size_o),
      .h1_imem_req_id_o     (h1_imem_req_id_o),
      .h1_imem_req_epoch_o  (h1_imem_req_epoch_o),
      .h1_imem_rsp_valid_i  (h1_imem_rsp_valid_i),
      .h1_imem_rsp_ready_o  (h1_imem_rsp_ready_o),
      .h1_imem_rsp_rdata_i  (h1_imem_rsp_rdata_i),
      .h1_imem_rsp_fault_i  (h1_imem_rsp_fault_i),
      .h1_imem_rsp_id_i     (h1_imem_rsp_id_i),
      .h1_imem_rsp_epoch_i  (h1_imem_rsp_epoch_i),
      .h1_imem_rsp_len_i    (h1_imem_rsp_len_i),
      .h1_dmem_req_valid_o  (h1_dmem_req_valid_o),
      .h1_dmem_req_ready_i  (h1_dmem_req_ready_i),
      .h1_dmem_req_we_o     (h1_dmem_req_we_o),
      .h1_dmem_req_addr_o   (h1_dmem_req_addr_o),
      .h1_dmem_req_size_o   (h1_dmem_req_size_o),
      .h1_dmem_req_wstrb_o  (h1_dmem_req_wstrb_o),
      .h1_dmem_req_wdata_o  (h1_dmem_req_wdata_o),
      .h1_dmem_req_amo_o    (h1_dmem_req_amo_o),
      .h1_dmem_req_amo_op_o (h1_dmem_req_amo_op_o),
      .h1_dmem_req_aq_o     (h1_dmem_req_aq_o),
      .h1_dmem_req_rl_o     (h1_dmem_req_rl_o),
      .h1_dmem_rsp_valid_i  (h1_dmem_rsp_valid_i),
      .h1_dmem_rsp_ready_o  (h1_dmem_rsp_ready_o),
      .h1_dmem_rsp_rdata_i  (h1_dmem_rsp_rdata_i),
      .h1_dmem_rsp_fault_i  (h1_dmem_rsp_fault_i),
      .h1_ext_write_valid_i (h1_ext_write_valid_i),
      .h1_ext_write_addr_i  (h1_ext_write_addr_i),
      .h1_ext_write_bytes_i (h1_ext_write_bytes_i),
      .b_h0_req_valid_i     (1'b0),
      .b_h0_prefer_borrowed_i(1'b0),
      .b_h0_op_i            (3'd0),
      .b_h0_rs1_i           (64'd0),
      .b_h0_rs2_i           (64'd0),
      .b_h0_rob_idx_i       ('0),
      .b_h0_prd_i           ('0),
      .b_h0_macro_tag_i     (8'd0),
      .b_h1_req_valid_i     (1'b0),
      .b_h1_op_i            (3'd0),
      .b_h1_rs1_i           (64'd0),
      .b_h1_rs2_i           (64'd0),
      .b_h1_rob_idx_i       ('0),
      .b_h1_prd_i           ('0),
      .b_h1_macro_tag_i     (8'd0),
      .coh_wb_snoop_en_i    (1'b1),
      .unconv_mpp_en_i      (1'b0),
      .pmu_auto_en_i        (1'b0),
      .h0_lane_quota_req_ovr_i(1'b0),
      .h0_lane_quota_val_ovr_i(5'd0),
      .o_pers_active_mode_o (pers_active_mode_o),
      .o_pers_switch_count_o(pers_switch_count_o),
      .o_h0_commit_ctr_o    (h0_commit_ctr_o),
      .o_h1_commit_ctr_o    (h1_commit_ctr_o),
      .o_h0_trap_valid_o    (h0_trap_valid_o),
      .o_h1_trap_valid_o    (h1_trap_valid_o),
      .o_h0_arch_pc_o       (h0_arch_pc_o),
      .o_h1_arch_pc_o       (h1_arch_pc_o),
      .o_h0_to_h1_smc_inv_valid_o (smt_h0_smc_inv_v_w),
      .o_h0_to_h1_smc_inv_addr_o  (smt_h0_smc_inv_addr_w),
      .o_h0_to_h1_smc_inv_all_o   (smt_h0_smc_inv_all_w),
      .h0_chimera_ztso_en_i (h0_chimera_ztso_en_i),
      .h1_chimera_ztso_en_i (h1_chimera_ztso_en_i)
  );

  // Wave 20A ARCH-P0-14: Live Dual-FE Co-Execution Arbiter when ENABLE_DUAL_FE_HOOK=1
  generate
    if (ENABLE_DUAL_FE_HOOK) begin : g_dual_fe_arb_top
      mosaic_dual_fe_arb #(
          .HOST_W    (4),
          .GUEST_W   (4),
          .OUT_W     (4),
          .PAYLOAD_W (64)
      ) u_dual_fe_arb (
          .clk_i                  (clk_i),
          .rst_n_i                (!rst_sync_c),
          .qos_mode_i             (dual_fe_qos_mode_i),
          .coexec_en_i            (dual_fe_coexec_en_i),
          .dual_backend_en_i      (1'b1),
          .host_valid_i           (1'b0),
          .host_lane_mask_i       (4'd0),
          .host_pc_i              (256'd0),
          .host_payload_i         (256'd0),
          .host_hart_id_i         (2'd0),
          .host_vmid_i            (8'd0),
          .host_asid_i            (16'd0),
          .guest_valid_i          (1'b0),
          .guest_lane_mask_i      (4'd0),
          .guest_pc_i             (256'd0),
          .guest_payload_i        (256'd0),
          .guest_hart_id_i        (2'd1),
          .guest_vmid_i           (8'd0),
          .guest_asid_i           (16'd0),
          .host_store_valid_i     (smt_h0_smc_inv_v_w),
          .host_store_addr_i      (smt_h0_smc_inv_addr_w),
          .host_fence_i_i         (smt_h0_smc_inv_all_w),
          .guest_uoc_inv_ready_i  (1'b1)
      );
    end else begin : g_dual_fe_arb_off
      /* verilator lint_off UNUSEDSIGNAL */
      wire _unused_smt_dual_fe = &{1'b0, dual_fe_qos_mode_i, dual_fe_coexec_en_i,
                                   smt_h0_smc_inv_v_w, smt_h0_smc_inv_addr_w, smt_h0_smc_inv_all_w};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate
  /* verilator lint_on PINMISSING */
  /* verilator lint_on PINCONNECTEMPTY */

endmodule

`default_nettype wire

`endif  // W4_CHIMERA_MPU_SMT_TOP_SV_
