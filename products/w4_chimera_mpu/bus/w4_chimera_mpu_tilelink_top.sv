// ============================================================================
// w4_chimera_mpu_tilelink_top.sv -- Full Production TileLink TL-UH / TL-C
// Product Top for MosaicRV W4-Chimera-MPU (Canonical Core + Live Ztso Snoop +
// 64-bit TileLink A/B/C/D/E Bridge with B-Probe wired straight to Ztso!).
// ============================================================================

`ifndef W4_CHIMERA_MPU_TILELINK_TOP_SV_
`define W4_CHIMERA_MPU_TILELINK_TOP_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_tilelink_top #(
    parameter int unsigned                HART_ID         = 0,
    parameter logic [63:0]                RESET_PC        = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU           = w4_chimera_mpu_pkg::W4_DEFAULT_SKU,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE          = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter bit                         ZTSO_SNOOP_EN   = w4_chimera_mpu_pkg::W4_ZTSO_SNOOP_EN,
    parameter int unsigned                RST_SYNC_STAGES = 2,
    parameter bit                         PMM_PMLEN16_EN  = 1'b0,
    parameter bit                         ENABLE_PG16K    = 1'b1,
    parameter bit                         L1_REG_DOUT_EN  = 1'b0,
    parameter bit                         ICG_EN          = 1'b1,
    parameter int unsigned                TL_SRC_W        = w4_chimera_mpu_pkg::W4_TL_SRC_W,
    parameter int unsigned                TL_SINK_W       = w4_chimera_mpu_pkg::W4_TL_SINK_W,
    parameter int unsigned                TL_SIZE_W       = w4_chimera_mpu_pkg::W4_TL_SIZE_W,
    parameter bit                         TL_C_COHERENT   = 1'b1,
    localparam int unsigned               XLEN            = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned               FETCH_N         = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned               REQ_ID_W        = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned               ROB_N           = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned               ROB_W           = (ROB_N <= 1) ? 1 : $clog2(ROB_N),
    localparam int unsigned               EPOCH_W         = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned               RET_N           = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned               LQ_N            = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES,
    localparam int unsigned               LQ_IDX_W        = (LQ_N <= 1) ? 1 : $clog2(LQ_N)
) (
    // --------------------------------------------------- Clock & Reset
    input  logic                    clk_i,
    input  logic                    rst_ni,

    // ------------------------------------------------- Runtime Controls
    input  logic                    cache_en_i,
    input  logic                    fab_dyn_i,
    input  logic [1:0]              fab_sched_mode_i,
    input  logic                    fe_bpu_en_i,
    input  logic                    fe_fast_fetch_en_i,
    input  logic                    ztso_force_en_i,

    // ---------------------------------------- TileLink TL-UH / TL-C Master
    output logic                    tl_a_valid_o,
    input  logic                    tl_a_ready_i,
    output logic [2:0]              tl_a_opcode_o,
    output logic [2:0]              tl_a_param_o,
    output logic [TL_SIZE_W-1:0]    tl_a_size_o,
    output logic [TL_SRC_W-1:0]     tl_a_source_o,
    output logic [XLEN-1:0]         tl_a_address_o,
    output logic [7:0]              tl_a_mask_o,
    output logic [XLEN-1:0]         tl_a_data_o,
    output logic                    tl_a_corrupt_o,
    output logic                    tl_a_dirty_wb_o,

    input  logic                    tl_b_valid_i,
    output logic                    tl_b_ready_o,
    input  logic [2:0]              tl_b_opcode_i,
    input  logic [1:0]              tl_b_param_i,
    input  logic [TL_SIZE_W-1:0]    tl_b_size_i,
    input  logic [TL_SRC_W-1:0]     tl_b_source_i,
    input  logic [XLEN-1:0]         tl_b_address_i,
    input  logic [7:0]              tl_b_mask_i,
    input  logic                    tl_b_corrupt_i,

    output logic                    tl_c_valid_o,
    input  logic                    tl_c_ready_i,
    output logic [2:0]              tl_c_opcode_o,
    output logic [2:0]              tl_c_param_o,
    output logic [TL_SIZE_W-1:0]    tl_c_size_o,
    output logic [TL_SRC_W-1:0]     tl_c_source_o,
    output logic [XLEN-1:0]         tl_c_address_o,
    output logic [XLEN-1:0]         tl_c_data_o,
    output logic                    tl_c_corrupt_o,

    input  logic                    tl_d_valid_i,
    output logic                    tl_d_ready_o,
    input  logic [2:0]              tl_d_opcode_i,
    input  logic [1:0]              tl_d_param_i,
    input  logic [TL_SIZE_W-1:0]    tl_d_size_i,
    input  logic [TL_SRC_W-1:0]     tl_d_source_i,
    input  logic [TL_SINK_W-1:0]    tl_d_sink_i,
    input  logic                    tl_d_denied_i,
    input  logic [XLEN-1:0]         tl_d_data_i,
    input  logic                    tl_d_corrupt_i,

    output logic                    tl_e_valid_o,
    input  logic                    tl_e_ready_i,
    output logic [TL_SINK_W-1:0]    tl_e_sink_o,

    // --------------------------------- Ztso & Coherence Observability
    output logic                    ztso_en_o,
    output logic                    ztso_replay_valid_o,
    output logic [ROB_W-1:0]        ztso_replay_rob_o,
    output logic [LQ_IDX_W-1:0]     ztso_replay_lq_idx_o,
    output logic                    ztso_snoop_busy_o,
    output logic [31:0]             ztso_replay_ctr_o,
    output logic                    coh_wr_valid_o,
    output logic [XLEN-1:0]         coh_wr_addr_o,
    output logic [3:0]              coh_wr_bytes_o,
    output logic                    coh_wr_all_o,

    // -------------------------------------- CLINT / PLIC / IMSIC Interrupts
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i,
    input  logic [XLEN-1:0]         mtime_i,

    // ------------------------------ Status, Vector Telemetry & RVFI Stream
    output logic                    wfi_halt_o,
    output logic                    inflight_busy_o,
    output logic [1:0]              priv_mode_o,
    output logic [XLEN-1:0]         arch_pc_o,
    output logic [31:0]             commit_ctr_o,
    output logic [31:0]             cycle_ctr_o,
    output logic                    trap_valid_o,
    output logic [XLEN-1:0]         trap_cause_o,
    output logic [XLEN-1:0]         trap_tval_o,
    output logic [XLEN-1:0]         trap_epc_o,
    output logic [31:0]             vec_macro_ctr_o,
    output logic [31:0]             vec_elem_ctr_o,
    output logic [31:0]             vec_retire_ctr_o,
    output logic [63:0]             vec_vlenb_o,
    output logic [63:0]             vec_vl_o,
    output logic [31:0]             product_id_o,
    output logic [2:0]              product_sku_o,
    output logic [2:0]              product_node_o,
    output logic [7:0]              geom_decode_w_o,
    output logic [7:0]              geom_rename_w_o,
    output logic [7:0]              geom_retire_w_o,
    output logic [15:0]             geom_rob_n_o,
    output logic [15:0]             geom_prf_n_o,
    output logic [7:0]              geom_lq_n_o,
    output logic [7:0]              geom_sq_n_o,
    output logic [7:0]              geom_lsu_n_o,
    output logic [7:0]              geom_fpu_n_o,
    output logic [7:0]              geom_vpu_lanes_o,
    output logic                    geom_sku_match_o,
    output logic [RET_N-1:0]        rvfi_valid_o,
    output logic [RET_N-1:0]        rvfi_trap_o,
    output logic [RET_N*XLEN-1:0]   rvfi_pc_o,
    output logic [RET_N*32-1:0]     rvfi_insn_o,
    output logic [RET_N-1:0]        rvfi_rd_we_o,
    output logic [RET_N*5-1:0]      rvfi_rd_addr_o,
    output logic [RET_N*XLEN-1:0]   rvfi_rd_wdata_o,
    output logic [RET_N-1:0]        rvfi_mem_we_o,
    output logic [RET_N*XLEN-1:0]   rvfi_mem_addr_o,
    output logic [RET_N*XLEN-1:0]   rvfi_mem_wdata_o,
    output logic [RET_N*3-1:0]      rvfi_mem_size_o,
    output logic [RET_N-1:0]        rvfi_csr_we_o,
    output logic [RET_N*12-1:0]     rvfi_csr_addr_o,
    output logic [RET_N*XLEN-1:0]   rvfi_csr_wdata_o
);

  logic                 rst_sync;

  logic                 imem_req_valid, imem_req_ready;
  logic [XLEN-1:0]      imem_req_addr;
  logic [2:0]           imem_req_size;
  logic [REQ_ID_W-1:0]  imem_req_id;
  logic [EPOCH_W-1:0]   imem_req_epoch;
  logic                 imem_rsp_valid, imem_rsp_ready;
  logic [XLEN-1:0]      imem_rsp_rdata;
  logic                 imem_rsp_fault;
  logic [REQ_ID_W-1:0]  imem_rsp_id;
  logic [EPOCH_W-1:0]   imem_rsp_epoch;
  logic [2:0]           imem_rsp_len;

  logic                 dmem_req_valid, dmem_req_ready;
  logic                 dmem_req_we;
  logic                 dmem_req_dirty_wb;
  logic [XLEN-1:0]      dmem_req_addr;
  logic [2:0]           dmem_req_size;
  logic [7:0]           dmem_req_wstrb;
  logic [XLEN-1:0]      dmem_req_wdata;
  logic                 dmem_req_amo;
  logic [3:0]           dmem_req_amo_op;
  logic                 dmem_req_aq;
  logic                 dmem_req_rl;
  logic                 dmem_rsp_valid, dmem_rsp_ready;
  logic [XLEN-1:0]      dmem_rsp_rdata;
  logic                 dmem_rsp_fault;

  logic                 tl_snoop_inv_valid;
  logic                 tl_snoop_inv_all;
  logic [XLEN-1:0]      tl_snoop_inv_pa;

  w4_chimera_mpu_top #(
      .HART_ID         (HART_ID),
      .RESET_PC        (RESET_PC),
      .SKU             (SKU),
      .NODE            (NODE),
      .ZTSO_SNOOP_EN   (ZTSO_SNOOP_EN),
      .RST_SYNC_STAGES (RST_SYNC_STAGES),
      .PMM_PMLEN16_EN  (PMM_PMLEN16_EN),
      .ENABLE_PG16K    (ENABLE_PG16K),
      .L1_REG_DOUT_EN  (L1_REG_DOUT_EN),
      .ICG_EN          (ICG_EN)
  ) u_mpu_core (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .rst_sync_o          (rst_sync),
      .cache_en_i          (cache_en_i),
      .fab_dyn_i           (fab_dyn_i),
      .fab_sched_mode_i    (fab_sched_mode_i),
      .fe_bpu_en_i         (fe_bpu_en_i),
      .fe_fast_fetch_en_i  (fe_fast_fetch_en_i),
      .ztso_force_en_i     (ztso_force_en_i),
      .imem_req_valid_o    (imem_req_valid),
      .imem_req_ready_i    (imem_req_ready),
      .imem_req_addr_o     (imem_req_addr),
      .imem_req_size_o     (imem_req_size),
      .imem_req_id_o       (imem_req_id),
      .imem_req_epoch_o    (imem_req_epoch),
      .imem_rsp_valid_i    (imem_rsp_valid),
      .imem_rsp_ready_o    (imem_rsp_ready),
      .imem_rsp_rdata_i    (imem_rsp_rdata),
      .imem_rsp_fault_i    (imem_rsp_fault),
      .imem_rsp_id_i       (imem_rsp_id),
      .imem_rsp_epoch_i    (imem_rsp_epoch),
      .imem_rsp_len_i      (imem_rsp_len),
      .dmem_req_valid_o    (dmem_req_valid),
      .dmem_req_ready_i    (dmem_req_ready),
      .dmem_req_we_o       (dmem_req_we),
      .dmem_req_dirty_wb_o (dmem_req_dirty_wb),
      .dmem_req_addr_o     (dmem_req_addr),
      .dmem_req_size_o     (dmem_req_size),
      .dmem_req_wstrb_o    (dmem_req_wstrb),
      .dmem_req_wdata_o    (dmem_req_wdata),
      .dmem_req_amo_o      (dmem_req_amo),
      .dmem_req_amo_op_o   (dmem_req_amo_op),
      .dmem_req_aq_o       (dmem_req_aq),
      .dmem_req_rl_o       (dmem_req_rl),
      .dmem_rsp_valid_i    (dmem_rsp_valid),
      .dmem_rsp_ready_o    (dmem_rsp_ready),
      .dmem_rsp_rdata_i    (dmem_rsp_rdata),
      .dmem_rsp_fault_i    (dmem_rsp_fault),
      .snoop_inv_valid_i   (tl_snoop_inv_valid),
      .snoop_inv_all_i     (tl_snoop_inv_all),
      .snoop_inv_pa_i      (tl_snoop_inv_pa),
      .ztso_en_o           (ztso_en_o),
      .ztso_replay_valid_o (ztso_replay_valid_o),
      .ztso_replay_rob_o   (ztso_replay_rob_o),
      .ztso_replay_lq_idx_o(ztso_replay_lq_idx_o),
      .ztso_snoop_busy_o   (ztso_snoop_busy_o),
      .ztso_replay_ctr_o   (ztso_replay_ctr_o),
      .coh_wr_valid_o      (coh_wr_valid_o),
      .coh_wr_addr_o       (coh_wr_addr_o),
      .coh_wr_bytes_o      (coh_wr_bytes_o),
      .coh_wr_all_o        (coh_wr_all_o),
      .irq_msip_i          (irq_msip_i),
      .irq_mtip_i          (irq_mtip_i),
      .irq_meip_i          (irq_meip_i),
      .irq_seip_i          (irq_seip_i),
      .mtime_i             (mtime_i),
      .wfi_halt_o          (wfi_halt_o),
      .inflight_busy_o     (inflight_busy_o),
      .priv_mode_o         (priv_mode_o),
      .arch_pc_o           (arch_pc_o),
      .commit_ctr_o        (commit_ctr_o),
      .cycle_ctr_o         (cycle_ctr_o),
      .trap_valid_o        (trap_valid_o),
      .trap_cause_o        (trap_cause_o),
      .trap_tval_o         (trap_tval_o),
      .trap_epc_o          (trap_epc_o),
      .vec_macro_ctr_o     (vec_macro_ctr_o),
      .vec_elem_ctr_o      (vec_elem_ctr_o),
      .vec_retire_ctr_o    (vec_retire_ctr_o),
      .vec_vlenb_o         (vec_vlenb_o),
      .vec_vl_o            (vec_vl_o),
      .product_id_o        (product_id_o),
      .product_sku_o       (product_sku_o),
      .product_node_o      (product_node_o),
      .geom_decode_w_o     (geom_decode_w_o),
      .geom_rename_w_o     (geom_rename_w_o),
      .geom_retire_w_o     (geom_retire_w_o),
      .geom_rob_n_o        (geom_rob_n_o),
      .geom_prf_n_o        (geom_prf_n_o),
      .geom_lq_n_o         (geom_lq_n_o),
      .geom_sq_n_o         (geom_sq_n_o),
      .geom_lsu_n_o        (geom_lsu_n_o),
      .geom_fpu_n_o        (geom_fpu_n_o),
      .geom_vpu_lanes_o    (geom_vpu_lanes_o),
      .geom_sku_match_o    (geom_sku_match_o),
      .rvfi_valid_o        (rvfi_valid_o),
      .rvfi_trap_o         (rvfi_trap_o),
      .rvfi_pc_o           (rvfi_pc_o),
      .rvfi_insn_o         (rvfi_insn_o),
      .rvfi_rd_we_o        (rvfi_rd_we_o),
      .rvfi_rd_addr_o      (rvfi_rd_addr_o),
      .rvfi_rd_wdata_o     (rvfi_rd_wdata_o),
      .rvfi_mem_we_o       (rvfi_mem_we_o),
      .rvfi_mem_addr_o     (rvfi_mem_addr_o),
      .rvfi_mem_wdata_o    (rvfi_mem_wdata_o),
      .rvfi_mem_size_o     (rvfi_mem_size_o),
      .rvfi_csr_we_o       (rvfi_csr_we_o),
      .rvfi_csr_addr_o     (rvfi_csr_addr_o),
      .rvfi_csr_wdata_o    (rvfi_csr_wdata_o),
      /* verilator lint_off PINCONNECTEMPTY */
      .chimera_inj_ready_o ()
      /* verilator lint_on PINCONNECTEMPTY */
  );

  w4_chimera_mpu_tilelink_bridge #(
      .ADDR_W        (XLEN),
      .DATA_W        (XLEN),
      .SRC_W         (TL_SRC_W),
      .SINK_W        (TL_SINK_W),
      .SIZE_W        (TL_SIZE_W),
      .REQ_ID_W      (REQ_ID_W),
      .EPOCH_W       (EPOCH_W),
      .TL_C_COHERENT (TL_C_COHERENT)
  ) u_tl_bridge (
      .clk_i             (clk_i),
      .rst_i             (rst_sync),
      .imem_req_valid_i  (imem_req_valid),
      .imem_req_ready_o  (imem_req_ready),
      .imem_req_addr_i   (imem_req_addr),
      .imem_req_size_i   (imem_req_size),
      .imem_req_id_i     (imem_req_id),
      .imem_req_epoch_i  (imem_req_epoch),
      .imem_rsp_valid_o  (imem_rsp_valid),
      .imem_rsp_ready_i  (imem_rsp_ready),
      .imem_rsp_rdata_o  (imem_rsp_rdata),
      .imem_rsp_fault_o  (imem_rsp_fault),
      .imem_rsp_id_o     (imem_rsp_id),
      .imem_rsp_epoch_o  (imem_rsp_epoch),
      .imem_rsp_len_o    (imem_rsp_len),
      .dmem_req_valid_i  (dmem_req_valid),
      .dmem_req_ready_o  (dmem_req_ready),
      .dmem_req_we_i     (dmem_req_we),
      .dmem_req_dirty_wb_i (dmem_req_dirty_wb),
      .dmem_req_deny_dirty_wb_i (1'b0),
      .dmem_req_addr_i   (dmem_req_addr),
      .dmem_req_size_i   (dmem_req_size),
      .dmem_req_wstrb_i  (dmem_req_wstrb),
      .dmem_req_wdata_i  (dmem_req_wdata),
      .dmem_req_amo_i    (dmem_req_amo),
      .dmem_req_amo_op_i (dmem_req_amo_op),
      .dmem_req_aq_i     (dmem_req_aq),
      .dmem_req_rl_i     (dmem_req_rl),
      .dmem_rsp_valid_o  (dmem_rsp_valid),
      .dmem_rsp_ready_i  (dmem_rsp_ready),
      .dmem_rsp_rdata_o  (dmem_rsp_rdata),
      .dmem_rsp_fault_o  (dmem_rsp_fault),
      .snoop_inv_valid_o (tl_snoop_inv_valid),
      .snoop_inv_all_o   (tl_snoop_inv_all),
      .snoop_inv_pa_o    (tl_snoop_inv_pa),
      .ztso_snoop_busy_i (ztso_snoop_busy_o),
      .tl_a_valid_o      (tl_a_valid_o),
      .tl_a_ready_i      (tl_a_ready_i),
      .tl_a_opcode_o     (tl_a_opcode_o),
      .tl_a_param_o      (tl_a_param_o),
      .tl_a_size_o       (tl_a_size_o),
      .tl_a_source_o     (tl_a_source_o),
      .tl_a_address_o    (tl_a_address_o),
      .tl_a_mask_o       (tl_a_mask_o),
      .tl_a_data_o       (tl_a_data_o),
      .tl_a_corrupt_o    (tl_a_corrupt_o),
      .tl_a_dirty_wb_o   (tl_a_dirty_wb_o),
      .tl_a_deny_dirty_wb_o (),
      .tl_b_valid_i      (tl_b_valid_i),
      .tl_b_ready_o      (tl_b_ready_o),
      .tl_b_opcode_i     (tl_b_opcode_i),
      .tl_b_param_i      (tl_b_param_i),
      .tl_b_size_i       (tl_b_size_i),
      .tl_b_source_i     (tl_b_source_i),
      .tl_b_address_i    (tl_b_address_i),
      .tl_b_mask_i       (tl_b_mask_i),
      .tl_b_corrupt_i    (tl_b_corrupt_i),
      .tl_c_valid_o      (tl_c_valid_o),
      .tl_c_ready_i      (tl_c_ready_i),
      .tl_c_opcode_o     (tl_c_opcode_o),
      .tl_c_param_o      (tl_c_param_o),
      .tl_c_size_o       (tl_c_size_o),
      .tl_c_source_o     (tl_c_source_o),
      .tl_c_address_o    (tl_c_address_o),
      .tl_c_data_o       (tl_c_data_o),
      .tl_c_corrupt_o    (tl_c_corrupt_o),
      .tl_d_valid_i      (tl_d_valid_i),
      .tl_d_ready_o      (tl_d_ready_o),
      .tl_d_opcode_i     (tl_d_opcode_i),
      .tl_d_param_i      (tl_d_param_i),
      .tl_d_size_i       (tl_d_size_i),
      .tl_d_source_i     (tl_d_source_i),
      .tl_d_sink_i       (tl_d_sink_i),
      .tl_d_denied_i     (tl_d_denied_i),
      .tl_d_data_i       (tl_d_data_i),
      .tl_d_corrupt_i    (tl_d_corrupt_i),
      .tl_e_valid_o      (tl_e_valid_o),
      .tl_e_ready_i      (tl_e_ready_i),
      .tl_e_sink_o       (tl_e_sink_o)
  );

endmodule : w4_chimera_mpu_tilelink_top

`default_nettype wire
`endif // W4_CHIMERA_MPU_TILELINK_TOP_SV_
