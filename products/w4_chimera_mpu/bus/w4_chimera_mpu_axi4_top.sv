// ============================================================================
// w4_chimera_mpu_axi4_top.sv -- Full Production AMBA AXI4 Product Top for
// MosaicRV W4-Chimera-MPU (Canonical Core + Live Ztso Snoop + 64-bit AXI4
// Master Bridge + Coherent Snoop Sideband + CLINT/PLIC/IMSIC IRQ + RVFI).
// ============================================================================

`ifndef W4_CHIMERA_MPU_AXI4_TOP_SV_
`define W4_CHIMERA_MPU_AXI4_TOP_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*coh_cmo_*"
`verilog
`endif

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_axi4_top #(
    parameter int unsigned                HART_ID         = 0,
    parameter logic [63:0]                RESET_PC        = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU           = w4_chimera_mpu_pkg::W4_DEFAULT_SKU,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE          = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter bit                         ZTSO_SNOOP_EN           = w4_chimera_mpu_pkg::W4_ZTSO_SNOOP_EN,
    parameter int unsigned                RST_SYNC_STAGES         = 2,
    parameter bit                         PMM_PMLEN16_EN          = w4_chimera_mpu_pkg::w4_sku_pmm_pmlen16(SKU),
    parameter bit                         ENABLE_PG16K            = w4_chimera_mpu_pkg::w4_sku_enable_pg16k(SKU),
    parameter bit                         L1_REG_DOUT_EN          = 1'b0,
    parameter bit                         ICG_EN                  = 1'b1,
    parameter bit                         ENABLE_W22_CSRS         = 1'b1,
    parameter bit                         ENABLE_AUX6_RENAME      = 1'b1,
    parameter bit                         ENABLE_CHIMERA_VM_FETCH = w4_chimera_mpu_pkg::w4_sku_chimera_vm_fetch(SKU),
    parameter logic [63:0]                EXPECTED_CFG_HASH       = 64'd0,
    parameter int unsigned                AXI_ID_W                = w4_chimera_mpu_pkg::W4_AXI_ID_W,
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

    // ------------------------------------------- 64-bit AMBA AXI4 Master
    output logic [AXI_ID_W-1:0]     m_axi_awid_o,
    output logic [XLEN-1:0]         m_axi_awaddr_o,
    output logic [7:0]              m_axi_awlen_o,
    output logic [2:0]              m_axi_awsize_o,
    output logic [1:0]              m_axi_awburst_o,
    output logic                    m_axi_awlock_o,
    output logic [3:0]              m_axi_awcache_o,
    output logic [2:0]              m_axi_awprot_o,
    output logic [3:0]              m_axi_awqos_o,
    output logic                    m_axi_awvalid_o,
    input  logic                    m_axi_awready_i,

    output logic [XLEN-1:0]         m_axi_wdata_o,
    output logic [7:0]              m_axi_wstrb_o,
    output logic                    m_axi_wlast_o,
    output logic                    m_axi_wvalid_o,
    input  logic                    m_axi_wready_i,

    input  logic [AXI_ID_W-1:0]     m_axi_bid_i,
    input  logic [1:0]              m_axi_bresp_i,
    input  logic                    m_axi_bvalid_i,
    output logic                    m_axi_bready_o,

    output logic [AXI_ID_W-1:0]     m_axi_arid_o,
    output logic [XLEN-1:0]         m_axi_araddr_o,
    output logic [7:0]              m_axi_arlen_o,
    output logic [2:0]              m_axi_arsize_o,
    output logic [1:0]              m_axi_arburst_o,
    output logic                    m_axi_arlock_o,
    output logic [3:0]              m_axi_arcache_o,
    output logic [2:0]              m_axi_arprot_o,
    output logic [3:0]              m_axi_arqos_o,
    output logic                    m_axi_arvalid_o,
    input  logic                    m_axi_arready_i,

    input  logic [AXI_ID_W-1:0]     m_axi_rid_i,
    input  logic [XLEN-1:0]         m_axi_rdata_i,
    input  logic [1:0]              m_axi_rresp_i,
    input  logic                    m_axi_rlast_i,
    input  logic                    m_axi_rvalid_i,
    output logic                    m_axi_rready_o,

    // --------------------------------- Coherent Snoop Sideband -> Ztso
    input  logic                    snoop_inv_valid_i,
    input  logic                    snoop_inv_all_i,
    input  logic [XLEN-1:0]         snoop_inv_pa_i,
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
    output logic [63:0]             product_cfg_hash_o,
    output logic                    cfg_hash_match_o,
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
    output logic [RET_N*XLEN-1:0]   rvfi_csr_wdata_o,
    // Optional Wave 22 / Chimera v2.5 sideband inputs (default 0 for legacy AXI4 TBs)
    input  logic                    pg16k_en_i              = 1'b0,
    input  logic [15:0]             entropy_seed_i          = 16'd0,
    input  logic                    chimera_cfg_valid_i     = 1'b0,
    input  logic [2:0]              chimera_cfg_op_i        = 3'd0,
    input  logic [9:0]              chimera_cfg_idx_i       = 10'd0,
    input  logic [2:0]              chimera_cfg_subword_i   = 3'd0,
    input  logic [63:0]             chimera_cfg_data_i      = 64'd0,
    input  logic                    chimera_xcmd_valid_i    = 1'b0,
    input  logic [2:0]              chimera_xcmd_op_i       = 3'd0,
    input  logic [63:0]             chimera_xcmd_arg_i      = 64'd0,
    // Wave 24 P0-17: External coherent Zicbom CMO propagation sideband
    output logic                    coh_cmo_valid_o,
    output logic [1:0]              coh_cmo_op_o,
    output logic [XLEN-1:0]         coh_cmo_pa_o,
    input  logic                    coh_cmo_ready_i         = 1'b1
);

  localparam logic [63:0] AXI4_ELAB_CFG_HASH = w4_chimera_mpu_pkg::w4_compute_cfg_hash64(
      SKU,
      8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH),
      8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH),
      16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES),
      16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS),
      8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS),
      8'(mosaic_cfg_pkg::MOSAIC_VEC_LANES),
      8'(mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES),
      16'(mosaic_cfg_pkg::MOSAIC_L1I_SETS),
      16'(mosaic_cfg_pkg::MOSAIC_L1D_SETS),
      8'(w4_chimera_mpu_pkg::w4_sku_br_ckpts(SKU)),
      16'(w4_chimera_mpu_pkg::w4_sku_fe_lbuf_lines(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_lb_depth(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_bpu_upd_n(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_fe_pf_n(SKU)),
      8'd1,
      ENABLE_CHIMERA_VM_FETCH,
      PMM_PMLEN16_EN,
      ENABLE_PG16K,
      ZTSO_SNOOP_EN,
      ENABLE_W22_CSRS,
      ENABLE_AUX6_RENAME,
      w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(SKU),
      w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU)
  );
  localparam bit AXI4_CFG_HASH_MATCH =
      (EXPECTED_CFG_HASH == 64'd0) || (AXI4_ELAB_CFG_HASH == EXPECTED_CFG_HASH);

  assign product_cfg_hash_o = AXI4_ELAB_CFG_HASH;
  assign cfg_hash_match_o   = AXI4_CFG_HASH_MATCH;

  logic                 rst_sync;

  // Core <-> Bridge native instruction bus
  logic                 imem_req_valid;
  logic                 imem_req_ready;
  logic [XLEN-1:0]      imem_req_addr;
  logic [2:0]           imem_req_size;
  logic [REQ_ID_W-1:0]  imem_req_id;
  logic [EPOCH_W-1:0]   imem_req_epoch;
  logic                 imem_rsp_valid;
  logic                 imem_rsp_ready;
  logic [XLEN-1:0]      imem_rsp_rdata;
  logic                 imem_rsp_fault;
  logic [REQ_ID_W-1:0]  imem_rsp_id;
  logic [EPOCH_W-1:0]   imem_rsp_epoch;
  logic [2:0]           imem_rsp_len;

  // Core <-> Bridge native data bus
  logic                 dmem_req_valid;
  logic                 dmem_req_ready;
  logic                 dmem_req_we;
  logic                 unused_dmem_dirty_wb;
  logic [XLEN-1:0]      dmem_req_addr;
  logic [2:0]           dmem_req_size;
  logic [7:0]           dmem_req_wstrb;
  logic [XLEN-1:0]      dmem_req_wdata;
  logic                 dmem_req_amo;
  logic [3:0]           dmem_req_amo_op;
  logic                 dmem_req_aq;
  logic                 dmem_req_rl;
  logic [1:0]           dmem_req_pbmt;
  logic                 dmem_rsp_valid;
  logic                 dmem_rsp_ready;
  logic [XLEN-1:0]      dmem_rsp_rdata;
  logic                 dmem_rsp_fault;

  w4_chimera_mpu_top #(
      .HART_ID                 (HART_ID),
      .RESET_PC                (RESET_PC),
      .SKU                     (SKU),
      .NODE                    (NODE),
      .ZTSO_SNOOP_EN           (ZTSO_SNOOP_EN),
      .RST_SYNC_STAGES         (RST_SYNC_STAGES),
      .PMM_PMLEN16_EN          (PMM_PMLEN16_EN),
      .ENABLE_PG16K            (ENABLE_PG16K),
      .L1_REG_DOUT_EN          (L1_REG_DOUT_EN),
      .ICG_EN                  (ICG_EN),
      .ENABLE_W22_CSRS         (ENABLE_W22_CSRS),
      .ENABLE_AUX6_RENAME      (ENABLE_AUX6_RENAME),
      .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
      .EXPECTED_CFG_HASH       (EXPECTED_CFG_HASH)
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
      .dmem_req_dirty_wb_o (unused_dmem_dirty_wb),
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
      .snoop_inv_valid_i   (snoop_inv_valid_i),
      .snoop_inv_all_i     (snoop_inv_all_i),
      .snoop_inv_pa_i      (snoop_inv_pa_i),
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
      .pg16k_en_i          (pg16k_en_i),
      .entropy_seed_i      (entropy_seed_i),
      .chimera_cfg_valid_i (chimera_cfg_valid_i),
      .chimera_cfg_op_i    (chimera_cfg_op_i),
      .chimera_cfg_idx_i   (chimera_cfg_idx_i),
      .chimera_cfg_subword_i(chimera_cfg_subword_i),
      .chimera_cfg_data_i  (chimera_cfg_data_i),
      .chimera_xcmd_valid_i(chimera_xcmd_valid_i),
      .chimera_xcmd_op_i   (chimera_xcmd_op_i),
      .chimera_xcmd_arg_i  (chimera_xcmd_arg_i),
      .dmem_req_pbmt_o     (dmem_req_pbmt),
      .coh_cmo_valid_o     (coh_cmo_valid_o),
      .coh_cmo_op_o        (coh_cmo_op_o),
      .coh_cmo_pa_o        (coh_cmo_pa_o),
      .coh_cmo_ready_i     (coh_cmo_ready_i),
      /* verilator lint_off PINCONNECTEMPTY */
      .chimera_inj_ready_o ()
      /* verilator lint_on PINCONNECTEMPTY */
  );

  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W   (XLEN),
      .DATA_W   (XLEN),
      .ID_W     (AXI_ID_W),
      .REQ_ID_W (REQ_ID_W),
      .EPOCH_W  (EPOCH_W)
  ) u_axi4_bridge (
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
      .dmem_req_addr_i   (dmem_req_addr),
      .dmem_req_size_i   (dmem_req_size),
      .dmem_req_wstrb_i  (dmem_req_wstrb),
      .dmem_req_wdata_i  (dmem_req_wdata),
      .dmem_req_amo_i    (dmem_req_amo),
      .dmem_req_amo_op_i (dmem_req_amo_op),
      .dmem_req_aq_i     (dmem_req_aq),
      .dmem_req_rl_i     (dmem_req_rl),
      .dmem_req_pbmt_i   (dmem_req_pbmt),
      .dmem_rsp_valid_o  (dmem_rsp_valid),
      .dmem_rsp_ready_i  (dmem_rsp_ready),
      .dmem_rsp_rdata_o  (dmem_rsp_rdata),
      .dmem_rsp_fault_o  (dmem_rsp_fault),
      .m_axi_awid_o      (m_axi_awid_o),
      .m_axi_awaddr_o    (m_axi_awaddr_o),
      .m_axi_awlen_o     (m_axi_awlen_o),
      .m_axi_awsize_o    (m_axi_awsize_o),
      .m_axi_awburst_o   (m_axi_awburst_o),
      .m_axi_awlock_o    (m_axi_awlock_o),
      .m_axi_awcache_o   (m_axi_awcache_o),
      .m_axi_awprot_o    (m_axi_awprot_o),
      .m_axi_awqos_o     (m_axi_awqos_o),
      .m_axi_awvalid_o   (m_axi_awvalid_o),
      .m_axi_awready_i   (m_axi_awready_i),
      .m_axi_wdata_o     (m_axi_wdata_o),
      .m_axi_wstrb_o     (m_axi_wstrb_o),
      .m_axi_wlast_o     (m_axi_wlast_o),
      .m_axi_wvalid_o    (m_axi_wvalid_o),
      .m_axi_wready_i    (m_axi_wready_i),
      .m_axi_bid_i       (m_axi_bid_i),
      .m_axi_bresp_i     (m_axi_bresp_i),
      .m_axi_bvalid_i    (m_axi_bvalid_i),
      .m_axi_bready_o    (m_axi_bready_o),
      .m_axi_arid_o      (m_axi_arid_o),
      .m_axi_araddr_o    (m_axi_araddr_o),
      .m_axi_arlen_o     (m_axi_arlen_o),
      .m_axi_arsize_o    (m_axi_arsize_o),
      .m_axi_arburst_o   (m_axi_arburst_o),
      .m_axi_arlock_o    (m_axi_arlock_o),
      .m_axi_arcache_o   (m_axi_arcache_o),
      .m_axi_arprot_o    (m_axi_arprot_o),
      .m_axi_arqos_o     (m_axi_arqos_o),
      .m_axi_arvalid_o   (m_axi_arvalid_o),
      .m_axi_arready_i   (m_axi_arready_i),
      .m_axi_rid_i       (m_axi_rid_i),
      .m_axi_rdata_i     (m_axi_rdata_i),
      .m_axi_rresp_i     (m_axi_rresp_i),
      .m_axi_rlast_i     (m_axi_rlast_i),
      .m_axi_rvalid_i    (m_axi_rvalid_i),
      .m_axi_rready_o    (m_axi_rready_o),
      .snoop_inv_valid_i (snoop_inv_valid_i),
      .snoop_inv_all_i   (snoop_inv_all_i),
      .snoop_inv_pa_i    (snoop_inv_pa_i)
  );

endmodule : w4_chimera_mpu_axi4_top

`default_nettype wire
`endif // W4_CHIMERA_MPU_AXI4_TOP_SV_
