// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// cl_mosaicrv.sv -- AWS EC2 F2 (VU47P / UltraScale+ xcup) Cloud-Ready Custom
// Logic (CL) Top Wrapper for MosaicRV W4-Chimera-MPU.
//
// Integrates:
//   1. Canonical MosaicRV Compute Complex:
//        - Default (`USE_CLUSTER_TOP = 1'b0`, `NUM_CORES = 1`):
//            `w4_chimera_mpu_axi4_top` (`SKU = SKU_STD_PROD`, `ENABLE_PG16K=1`,
//            `PMM_PMLEN16_EN=1`, full RVA23U64+RVA23S64+RVV 1.0+Ztso+Zacas).
//        - Optional Multi-Core Cluster (`USE_CLUSTER_TOP = 1'b1`, `NUM_CORES`
//            in {1, 2}, guarded by `` `ifdef CL_MOSAICRV_ENABLE_CLUSTER ``):
//            `w4_cluster_top` with coherent MoXOR-L2 + ACLINT + UART16550.
//   2. AWS F2 Shell OCL (`cl_mosaicrv_ocl_regs`):
//        - 32-bit AXI4-Lite CSR/control bank with <8 us cycle-exact hardware
//          response watchdog (default 256 cycles = 2.048 us @ 125 MHz /
//          1.024 us @ 250 MHz), live `BUILD_GIT_SHA`, `CFG_HASH`, `SKU_ID`,
//          core run/reset control, UART TX/RX polling FIFOs, and telemetry.
//   3. AWS F2 Shell HBM/DDR/PCIM 512-bit AXI4 Master (`cl_mosaicrv_axi_bridge`):
//        - 64-bit -> 512-bit width & 64B cache-line burst adapter.
//        - Hardwired ZERO `cl_sh_ddr_awlock` / `cl_sh_ddr_arlock` (`1'b0`)
//          with live simulation SVA per AWS F2 Shell Errata.
//   4. AWS F2 Reset Synchronizer & PCIe FLR (`sh_cl_flr_assert` / `cl_sh_flr_done`):
//        - 2-stage async-assert, sync-deassert reset synchronizer.
//        - Deterministic FLR quiesce/reset FSM pulsing `cl_sh_flr_done`.
//
// Strictly synthesizable SystemVerilog; zero $mod/$div/$dlatch;
// Lint-clean under -Wall and slang-tidy; R01 clean.
// ============================================================================

`ifndef CL_MOSAICRV_SV_
`define CL_MOSAICRV_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "w4_chimera_mpu_pkg.sv"
`include "cl_mosaicrv_ocl_regs.sv"
`include "cl_mosaicrv_axi_bridge.sv"

module cl_mosaicrv #(
    parameter bit                         USE_CLUSTER_TOP = 1'b0,
    parameter int unsigned                NUM_CORES       = 1,    // 1 (default) or 2 (cluster mode)
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU           = w4_chimera_mpu_pkg::SKU_STD_PROD,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE          = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter logic [63:0]                RESET_PC        = 64'h0000_0000_8000_0000,
    parameter bit                         PMM_PMLEN16_EN  = 1'b1,
    parameter bit                         ENABLE_PG16K    = 1'b1,
    parameter int unsigned                OCL_WDG_CYCLES  = 256,  // 2.048 us @ 125 MHz (<8 us)
    parameter logic [31:0]                BUILD_GIT_SHA   = 32'h62CB_4357,
    parameter logic [31:0]                CFG_HASH        = 32'h2301_05D8, // Low 32b of W4_STD_PROD manifest hash
    parameter logic [31:0]                SKU_ID          = 32'h0000_0004,
    parameter bit                         CORE_AUTO_START = 1'b0,
    parameter int unsigned                M_AXI_ID_W      = 16,
    localparam int unsigned               S_AXI_ID_W      = 4,
    localparam int unsigned               ADDR_W          = 64,
    localparam int unsigned               M_DATA_W        = 512,
    localparam int unsigned               M_STRB_W        = M_DATA_W / 8
) (
    // ------------------------------------------- AWS F2 Shell Clock, Reset & FLR
    input  logic                    clk_main_a0,
    input  logic                    rst_main_n,
    input  logic                    sh_cl_flr_assert,
    output logic                    cl_sh_flr_done,

    // ------------------------------------------- AWS F2 Shell OCL (32b AXI4-Lite)
    input  logic [31:0]             sh_ocl_awaddr,
    input  logic                    sh_ocl_awvalid,
    output logic                    ocl_sh_awready,

    input  logic [31:0]             sh_ocl_wdata,
    input  logic [3:0]              sh_ocl_wstrb,
    input  logic                    sh_ocl_wvalid,
    output logic                    ocl_sh_wready,

    output logic [1:0]              ocl_sh_bresp,
    output logic                    ocl_sh_bvalid,
    input  logic                    sh_ocl_bready,

    input  logic [31:0]             sh_ocl_araddr,
    input  logic                    sh_ocl_arvalid,
    output logic                    ocl_sh_arready,

    output logic [31:0]             ocl_sh_rdata,
    output logic [1:0]              ocl_sh_rresp,
    output logic                    ocl_sh_rvalid,
    input  logic                    sh_ocl_rready,

    // ------------------------------------------- AWS F2 Shell HBM/DDR/PCIM (512b AXI4)
    output logic [M_AXI_ID_W-1:0]   cl_sh_ddr_awid,
    output logic [ADDR_W-1:0]       cl_sh_ddr_awaddr,
    output logic [7:0]              cl_sh_ddr_awlen,
    output logic [2:0]              cl_sh_ddr_awsize,
    output logic [1:0]              cl_sh_ddr_awburst,
    output logic                    cl_sh_ddr_awlock,
    output logic [3:0]              cl_sh_ddr_awcache,
    output logic [2:0]              cl_sh_ddr_awprot,
    output logic [3:0]              cl_sh_ddr_awqos,
    output logic                    cl_sh_ddr_awvalid,
    input  logic                    sh_cl_ddr_awready,

    output logic [M_DATA_W-1:0]     cl_sh_ddr_wdata,
    output logic [M_STRB_W-1:0]     cl_sh_ddr_wstrb,
    output logic                    cl_sh_ddr_wlast,
    output logic                    cl_sh_ddr_wvalid,
    input  logic                    sh_cl_ddr_wready,

    input  logic [M_AXI_ID_W-1:0]   sh_cl_ddr_bid,
    input  logic [1:0]              sh_cl_ddr_bresp,
    input  logic                    sh_cl_ddr_bvalid,
    output logic                    cl_sh_ddr_bready,

    output logic [M_AXI_ID_W-1:0]   cl_sh_ddr_arid,
    output logic [ADDR_W-1:0]       cl_sh_ddr_araddr,
    output logic [7:0]              cl_sh_ddr_arlen,
    output logic [2:0]              cl_sh_ddr_arsize,
    output logic [1:0]              cl_sh_ddr_arburst,
    output logic                    cl_sh_ddr_arlock,
    output logic [3:0]              cl_sh_ddr_arcache,
    output logic [2:0]              cl_sh_ddr_arprot,
    output logic [3:0]              cl_sh_ddr_arqos,
    output logic                    cl_sh_ddr_arvalid,
    input  logic                    sh_cl_ddr_arready,

    input  logic [M_AXI_ID_W-1:0]   sh_cl_ddr_rid,
    input  logic [M_DATA_W-1:0]     sh_cl_ddr_rdata,
    input  logic [1:0]              sh_cl_ddr_rresp,
    input  logic                    sh_cl_ddr_rlast,
    input  logic                    sh_cl_ddr_rvalid,
    output logic                    cl_sh_ddr_rready,

    // ---------------------------------- Downstream OCL Extension / Watchdog Port
    output logic                    ocl_ext_req_valid_o,
    output logic                    ocl_ext_req_we_o,
    output logic [11:0]             ocl_ext_req_addr_o,
    output logic [31:0]             ocl_ext_req_wdata_o,
    output logic [3:0]              ocl_ext_req_wstrb_o,
    input  logic                    ocl_ext_rsp_valid_i = 1'b0,
    input  logic [31:0]             ocl_ext_rsp_rdata_i = 32'd0,
    input  logic                    ocl_ext_rsp_err_i   = 1'b0,

    // ------------------------------------------- Status / Diagnostics
    output logic [31:0]             cl_status_o,
    output logic [31:0]             cl_wdg_timeout_cnt_o,
    output logic [15:0]             cl_lock_stripped_cnt_o
);

  localparam logic [31:0] UART_MMIO_BASE     = mosaic_cfg_pkg::MOSAIC_UART_BASE[31:0];
  localparam logic [31:0] UART_MMIO_ALT_BASE = 32'h1000_0000;
  localparam logic [1:0]  AXI_RESP_OKAY      = 2'b00;

  // =========================================================================
  // 1. 2-Stage Active-Low Reset Synchronizer (Async Assert, Sync Deassert)
  // =========================================================================
  logic rst_sync_s0_q;
  logic rst_sync_s1_q;
  logic sync_rst_n;

  always_ff @(posedge clk_main_a0 or negedge rst_main_n) begin : ff_rst_sync
    if (!rst_main_n) begin
      rst_sync_s0_q <= 1'b0;
      rst_sync_s1_q <= 1'b0;
    end else begin
      rst_sync_s0_q <= 1'b1;
      rst_sync_s1_q <= rst_sync_s0_q;
    end
  end
  assign sync_rst_n = rst_sync_s1_q;

  // =========================================================================
  // 2. AWS EC2 F2 Function-Level Reset (FLR) Handshake FSM
  // =========================================================================
  typedef enum logic [1:0] {
    FLR_IDLE  = 2'd0,
    FLR_DRAIN = 2'd1,
    FLR_DONE  = 2'd2,
    FLR_WAIT  = 2'd3
  } flr_state_e;

  flr_state_e flr_state_q;
  logic [3:0] flr_cnt_q;
  logic       flr_done_q;
  logic       flr_reset_active_c;

  assign flr_reset_active_c = (flr_state_q == FLR_DRAIN) || (flr_state_q == FLR_DONE);
  assign cl_sh_flr_done     = flr_done_q;

  always_ff @(posedge clk_main_a0 or negedge sync_rst_n) begin : ff_flr_fsm
    if (!sync_rst_n) begin
      flr_state_q <= FLR_IDLE;
      flr_cnt_q   <= 4'd0;
      flr_done_q  <= 1'b0;
    end else begin
      flr_done_q <= 1'b0;
      case (flr_state_q)
        FLR_IDLE: begin
          if (sh_cl_flr_assert) begin
            flr_cnt_q   <= 4'd0;
            flr_state_q <= FLR_DRAIN;
          end
        end
        FLR_DRAIN: begin
          if (flr_cnt_q == 4'd7) begin
            flr_done_q  <= 1'b1;
            flr_state_q <= FLR_DONE;
          end else begin
            flr_cnt_q <= flr_cnt_q + 4'd1;
          end
        end
        FLR_DONE: begin
          flr_state_q <= sh_cl_flr_assert ? FLR_WAIT : FLR_IDLE;
        end
        FLR_WAIT: begin
          if (!sh_cl_flr_assert) begin
            flr_state_q <= FLR_IDLE;
          end
        end
        default: flr_state_q <= FLR_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 3. OCL Control, Watchdog, UART FIFOs & Telemetry Signals
  // =========================================================================
  logic        ocl_core_run;
  logic        ocl_core_soft_rst;
  logic        ocl_cache_en;
  logic        ocl_fe_bpu_en;
  logic        ocl_fe_fast_fetch_en;
  logic        ocl_ztso_force_en;
  logic        ocl_pg16k_en;

  logic [31:0] core_product_id;
  // Width-agnostic SKU wire (`$bits(w4_sku_e)`: 2-bit on 62cb4357, 3-bit post-S1 merge)
  logic [$bits(w4_chimera_mpu_pkg::w4_sku_e)-1:0] core_product_sku;
  logic [2:0]  core_product_node;
  logic        core_geom_sku_match;
  logic        core_wfi_halt;
  logic        core_inflight_busy;
  logic [1:0]  core_priv_mode;
  logic        core_ztso_en;
  logic [63:0] core_arch_pc;
  logic [31:0] core_commit_ctr;
  logic [31:0] core_cycle_ctr;
  logic        core_trap_valid;
  logic [63:0] core_trap_cause;
  logic [63:0] core_trap_epc;
  logic [31:0] core_vec_retire_ctr;
  logic [31:0] core_ztso_replay_ctr;
  logic [15:0] core_ras_fault_cnt;

  logic [15:0] br_inflight_cnt;
  logic [15:0] br_axi_err_cnt;
  logic [15:0] br_lock_stripped_cnt;
  logic        br_axi_lock_viol;

  logic        uart_tx_push_c;
  logic [7:0]  uart_tx_data_c;
  logic        uart_tx_full_w;
  logic        uart_rx_pop_c;
  logic [7:0]  uart_rx_data_w;
  logic        uart_rx_valid_w;

  logic        wdg_timeout_pulse_w;

  // Combined active-low reset for compute core & AXI bridge
  logic        core_rst_n_c;
  logic        bridge_rst_n_c;
  assign core_rst_n_c   = sync_rst_n && ocl_core_run && !ocl_core_soft_rst && !flr_reset_active_c;
  assign bridge_rst_n_c = sync_rst_n && !flr_reset_active_c;

  cl_mosaicrv_ocl_regs #(
      .ADDR_W          (32),
      .DATA_W          (32),
      .WDG_CYCLES      (OCL_WDG_CYCLES),
      .BUILD_GIT_SHA   (BUILD_GIT_SHA),
      .CFG_HASH        (CFG_HASH),
      .SKU_ID          (SKU_ID),
      .NUM_CORES       (NUM_CORES),
      .CORE_AUTO_START (CORE_AUTO_START)
  ) u_ocl_regs (
      .clk_i               (clk_main_a0),
      .rst_ni              (sync_rst_n),
      .s_ocl_awaddr_i      (sh_ocl_awaddr),
      .s_ocl_awvalid_i     (sh_ocl_awvalid),
      .s_ocl_awready_o     (ocl_sh_awready),
      .s_ocl_wdata_i       (sh_ocl_wdata),
      .s_ocl_wstrb_i       (sh_ocl_wstrb),
      .s_ocl_wvalid_i      (sh_ocl_wvalid),
      .s_ocl_wready_o      (ocl_sh_wready),
      .s_ocl_bresp_o       (ocl_sh_bresp),
      .s_ocl_bvalid_o      (ocl_sh_bvalid),
      .s_ocl_bready_i      (sh_ocl_bready),
      .s_ocl_araddr_i      (sh_ocl_araddr),
      .s_ocl_arvalid_i     (sh_ocl_arvalid),
      .s_ocl_arready_o     (ocl_sh_arready),
      .s_ocl_rdata_o       (ocl_sh_rdata),
      .s_ocl_rresp_o       (ocl_sh_rresp),
      .s_ocl_rvalid_o      (ocl_sh_rvalid),
      .s_ocl_rready_i      (sh_ocl_rready),
      .ext_req_valid_o     (ocl_ext_req_valid_o),
      .ext_req_we_o        (ocl_ext_req_we_o),
      .ext_req_addr_o      (ocl_ext_req_addr_o),
      .ext_req_wdata_o     (ocl_ext_req_wdata_o),
      .ext_req_wstrb_o     (ocl_ext_req_wstrb_o),
      .ext_rsp_valid_i     (ocl_ext_rsp_valid_i),
      .ext_rsp_rdata_i     (ocl_ext_rsp_rdata_i),
      .ext_rsp_err_i       (ocl_ext_rsp_err_i),
      .core_run_o          (ocl_core_run),
      .core_soft_rst_o     (ocl_core_soft_rst),
      .cache_en_o          (ocl_cache_en),
      .fe_bpu_en_o         (ocl_fe_bpu_en),
      .fe_fast_fetch_en_o  (ocl_fe_fast_fetch_en),
      .ztso_force_en_o     (ocl_ztso_force_en),
      .pg16k_en_o          (ocl_pg16k_en),
      .product_id_i        (core_product_id),
      .product_sku_i       (4'(core_product_sku)),
      .product_node_i      (core_product_node),
      .geom_sku_match_i    (core_geom_sku_match),
      .wfi_halt_i          (core_wfi_halt),
      .inflight_busy_i     (core_inflight_busy),
      .priv_mode_i         (core_priv_mode),
      .ztso_en_i           (core_ztso_en),
      .flr_active_i        (flr_reset_active_c),
      .arch_pc_i           (core_arch_pc),
      .commit_ctr_i        (core_commit_ctr),
      .cycle_ctr_i         (core_cycle_ctr),
      .trap_valid_i        (core_trap_valid),
      .trap_cause_i        (core_trap_cause),
      .trap_epc_i          (core_trap_epc),
      .vec_retire_ctr_i    (core_vec_retire_ctr),
      .ztso_replay_ctr_i   (core_ztso_replay_ctr),
      .ras_fault_cnt_i     (core_ras_fault_cnt),
      .axi_err_cnt_i       (br_axi_err_cnt),
      .axi_inflight_cnt_i  (br_inflight_cnt),
      .axi_lock_viol_i     (br_axi_lock_viol),
      .uart_tx_push_i      (uart_tx_push_c),
      .uart_tx_data_i      (uart_tx_data_c),
      .uart_tx_full_o      (uart_tx_full_w),
      .uart_rx_pop_i       (uart_rx_pop_c),
      .uart_rx_data_o      (uart_rx_data_w),
      .uart_rx_valid_o     (uart_rx_valid_w),
      .wdg_timeout_cnt_o   (cl_wdg_timeout_cnt_o),
      .wdg_timeout_pulse_o (wdg_timeout_pulse_w)
  );

  // =========================================================================
  // 4. Core / Cluster 64-bit AXI4 Wires + Free-Running mtime Counter
  // =========================================================================
  logic [63:0] mtime_q;
  always_ff @(posedge clk_main_a0 or negedge core_rst_n_c) begin : ff_mtime
    if (!core_rst_n_c) begin
      mtime_q <= 64'd0;
    end else begin
      mtime_q <= mtime_q + 64'd1;
    end
  end

  logic [S_AXI_ID_W-1:0] core_awid;
  logic [ADDR_W-1:0]     core_awaddr;
  logic [7:0]            core_awlen;
  logic [2:0]            core_awsize;
  logic [1:0]            core_awburst;
  logic                  core_awlock;
  logic [3:0]            core_awcache;
  logic [2:0]            core_awprot;
  logic [3:0]            core_awqos;
  logic                  core_awvalid;
  logic                  core_awready;

  logic [63:0]           core_wdata;
  logic [7:0]            core_wstrb;
  logic                  core_wlast;
  logic                  core_wvalid;
  logic                  core_wready;

  logic [S_AXI_ID_W-1:0] core_bid;
  logic [1:0]            core_bresp;
  logic                  core_bvalid;
  logic                  core_bready;

  logic [S_AXI_ID_W-1:0] core_arid;
  logic [ADDR_W-1:0]     core_araddr;
  logic [7:0]            core_arlen;
  logic [2:0]            core_arsize;
  logic [1:0]            core_arburst;
  logic                  core_arlock;
  logic [3:0]            core_arcache;
  logic [2:0]            core_arprot;
  logic [3:0]            core_arqos;
  logic                  core_arvalid;
  logic                  core_arready;

  logic [S_AXI_ID_W-1:0] core_rid;
  logic [63:0]           core_rdata;
  logic [1:0]            core_rresp;
  logic                  core_rlast;
  logic                  core_rvalid;
  logic                  core_rready;

  // =========================================================================
  // 5. Canonical W4-Chimera-MPU Compute Complex Instantiation
  // =========================================================================
  generate
`ifdef CL_MOSAICRV_ENABLE_CLUSTER
    if (USE_CLUSTER_TOP) begin : gen_cluster_complex
      logic        cl_uart_tx_valid;
      logic [7:0]  cl_uart_tx_data;
      logic        cl_uart_rx_ready;
      logic [NUM_CORES-1:0] cl_core_wfi;
      logic [NUM_CORES-1:0] cl_core_fenced;
      logic        cl_bus_clamp;

      w4_cluster_top #(
          .NUM_CORES       (NUM_CORES),
          .NUM_BANKS       (2),
          .L2_WAYS         (4),
          .L2_SETS         (32),
          .ENABLE_XOR_COMP (1),
          .ENABLE_XVER_RAS (1'b1),
          .POD_MODE_EN     (1'b0),
          .SKU             (SKU),
          .NODE            (NODE),
          .RESET_PC        (RESET_PC)
      ) u_cluster (
          .clk_i              (clk_main_a0),
          .rst_ni             (core_rst_n_c),
          .safety_rst_n_i     (sync_rst_n),
          .cache_en_i         (ocl_cache_en),
          .fe_bpu_en_i        (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i (ocl_fe_fast_fetch_en),
          .ztso_force_en_i    (ocl_ztso_force_en),
          .pg16k_en_i         (ocl_pg16k_en),
          .uart_tx_valid_o    (cl_uart_tx_valid),
          .uart_tx_ready_i    (!uart_tx_full_w),
          .uart_tx_data_o     (cl_uart_tx_data),
          .uart_rx_valid_i    (uart_rx_valid_w),
          .uart_rx_ready_o    (cl_uart_rx_ready),
          .uart_rx_data_i     (uart_rx_data_w),
          .m_axi_awid_o       (core_awid),
          .m_axi_awaddr_o     (core_awaddr),
          .m_axi_awlen_o      (core_awlen),
          .m_axi_awsize_o     (core_awsize),
          .m_axi_awburst_o    (core_awburst),
          .m_axi_awlock_o     (core_awlock),
          .m_axi_awcache_o    (core_awcache),
          .m_axi_awprot_o     (core_awprot),
          .m_axi_awqos_o      (core_awqos),
          .m_axi_awvalid_o    (core_awvalid),
          .m_axi_awready_i    (core_awready),
          .m_axi_wdata_o      (core_wdata),
          .m_axi_wstrb_o      (core_wstrb),
          .m_axi_wlast_o      (core_wlast),
          .m_axi_wvalid_o     (core_wvalid),
          .m_axi_wready_i     (core_wready),
          .m_axi_bid_i        (core_bid),
          .m_axi_bresp_i      (core_bresp),
          .m_axi_bvalid_i     (core_bvalid),
          .m_axi_bready_o     (core_bready),
          .m_axi_arid_o       (core_arid),
          .m_axi_araddr_o     (core_araddr),
          .m_axi_arlen_o      (core_arlen),
          .m_axi_arsize_o     (core_arsize),
          .m_axi_arburst_o    (core_arburst),
          .m_axi_arlock_o     (core_arlock),
          .m_axi_arcache_o    (core_arcache),
          .m_axi_arprot_o     (core_arprot),
          .m_axi_arqos_o      (core_arqos),
          .m_axi_arvalid_o    (core_arvalid),
          .m_axi_arready_i    (core_arready),
          .m_axi_rid_i        (core_rid),
          .m_axi_rdata_i      (core_rdata),
          .m_axi_rresp_i      (core_rresp),
          .m_axi_rlast_i      (core_rlast),
          .m_axi_rvalid_i     (core_rvalid),
          .m_axi_rready_o     (core_rready),
          .core_wfi_o         (cl_core_wfi),
          .core_fenced_o      (cl_core_fenced),
          .cluster_bus_clamp_o(cl_bus_clamp)
      );

      assign uart_tx_push_c       = cl_uart_tx_valid;
      assign uart_tx_data_c       = cl_uart_tx_data;
      assign uart_rx_pop_c        = cl_uart_rx_ready && uart_rx_valid_w;
      assign core_product_id      = w4_chimera_mpu_pkg::W4_PRODUCT_ID;
      assign core_product_sku     = SKU;
      assign core_product_node    = NODE;
      assign core_geom_sku_match  = 1'b1;
      assign core_wfi_halt        = &cl_core_wfi;
      assign core_inflight_busy   = 1'b0;
      assign core_priv_mode       = 2'b11;
      assign core_ztso_en         = ocl_ztso_force_en;
      assign core_arch_pc         = 64'd0;
      assign core_commit_ctr      = 32'd0;
      assign core_cycle_ctr       = mtime_q[31:0];
      assign core_trap_valid      = 1'b0;
      assign core_trap_cause      = 64'd0;
      assign core_trap_epc        = 64'd0;
      assign core_vec_retire_ctr  = 32'd0;
      assign core_ztso_replay_ctr = 32'd0;
      assign core_ras_fault_cnt   = {14'd0, cl_bus_clamp, |cl_core_fenced};
    end else
`endif
    begin : gen_single_core_axi4
      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_axi4_top #(
          .HART_ID         (0),
          .RESET_PC        (RESET_PC),
          .SKU             (SKU),
          .NODE            (NODE),
          .ZTSO_SNOOP_EN   (1'b1),
          .RST_SYNC_STAGES (2),
          .PMM_PMLEN16_EN  (PMM_PMLEN16_EN),
          .ENABLE_PG16K    (ENABLE_PG16K),
          .L1_REG_DOUT_EN  (1'b0),
          .ICG_EN          (1'b0), // FPGA-friendly: avoid ASIC latch-based ICG cells on xcup
          .AXI_ID_W        (S_AXI_ID_W)
      ) u_w4_core (
          .clk_i               (clk_main_a0),
          .rst_ni              (core_rst_n_c),
          .cache_en_i          (ocl_cache_en),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (ocl_fe_bpu_en),
          .fe_fast_fetch_en_i  (ocl_fe_fast_fetch_en),
          .ztso_force_en_i     (ocl_ztso_force_en),
          .m_axi_awid_o        (core_awid),
          .m_axi_awaddr_o      (core_awaddr),
          .m_axi_awlen_o       (core_awlen),
          .m_axi_awsize_o      (core_awsize),
          .m_axi_awburst_o     (core_awburst),
          .m_axi_awlock_o      (core_awlock),
          .m_axi_awcache_o     (core_awcache),
          .m_axi_awprot_o      (core_awprot),
          .m_axi_awqos_o       (core_awqos),
          .m_axi_awvalid_o     (core_awvalid),
          .m_axi_awready_i     (core_awready),
          .m_axi_wdata_o       (core_wdata),
          .m_axi_wstrb_o       (core_wstrb),
          .m_axi_wlast_o       (core_wlast),
          .m_axi_wvalid_o      (core_wvalid),
          .m_axi_wready_i      (core_wready),
          .m_axi_bid_i         (core_bid),
          .m_axi_bresp_i       (core_bresp),
          .m_axi_bvalid_i      (core_bvalid),
          .m_axi_bready_o      (core_bready),
          .m_axi_arid_o        (core_arid),
          .m_axi_araddr_o      (core_araddr),
          .m_axi_arlen_o       (core_arlen),
          .m_axi_arsize_o      (core_arsize),
          .m_axi_arburst_o     (core_arburst),
          .m_axi_arlock_o      (core_arlock),
          .m_axi_arcache_o     (core_arcache),
          .m_axi_arprot_o      (core_arprot),
          .m_axi_arqos_o       (core_arqos),
          .m_axi_arvalid_o     (core_arvalid),
          .m_axi_arready_i     (core_arready),
          .m_axi_rid_i         (core_rid),
          .m_axi_rdata_i       (core_rdata),
          .m_axi_rresp_i       (core_rresp),
          .m_axi_rlast_i       (core_rlast),
          .m_axi_rvalid_i      (core_rvalid),
          .m_axi_rready_o      (core_rready),
          .snoop_inv_valid_i   (1'b0),
          .snoop_inv_all_i     (1'b0),
          .snoop_inv_pa_i      (64'd0),
          .ztso_en_o           (core_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (),
          .ztso_replay_ctr_o   (core_ztso_replay_ctr),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),
          .irq_msip_i          (1'b0),
          .irq_mtip_i          (1'b0),
          .irq_meip_i          (1'b0),
          .irq_seip_i          (1'b0),
          .mtime_i             (mtime_q),
          .wfi_halt_o          (core_wfi_halt),
          .inflight_busy_o     (core_inflight_busy),
          .priv_mode_o         (core_priv_mode),
          .arch_pc_o           (core_arch_pc),
          .commit_ctr_o        (core_commit_ctr),
          .cycle_ctr_o         (core_cycle_ctr),
          .trap_valid_o        (core_trap_valid),
          .trap_cause_o        (core_trap_cause),
          .trap_tval_o         (),
          .trap_epc_o          (core_trap_epc),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (core_vec_retire_ctr),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (core_product_id),
          .product_sku_o       (core_product_sku),
          .product_node_o      (core_product_node),
          .geom_decode_w_o     (),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (),
          .geom_rob_n_o        (),
          .geom_prf_n_o        (),
          .geom_lq_n_o         (),
          .geom_sq_n_o         (),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (core_geom_sku_match),
          .product_cfg_hash_o  (),
          .cfg_hash_match_o    (),
          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    ()
      );
      /* verilator lint_on PINCONNECTEMPTY */

      assign core_ras_fault_cnt = 16'd0;
    end
  endgenerate

  // =========================================================================
  // 6. Local UART 16550A-Compatible MMIO Intercept (0x1000_0000..0x1000_0FFF)
  //    vs HBM/DDR 64-bit -> 512-bit AXI4 Bridge Demux
  // =========================================================================
  logic        br_awvalid, br_awready;
  logic        br_wvalid,  br_wready;
  logic [S_AXI_ID_W-1:0] br_bid;
  logic [1:0]  br_bresp;
  logic        br_bvalid,  br_bready;

  logic        br_arvalid, br_arready;
  logic [S_AXI_ID_W-1:0] br_rid;
  logic [63:0] br_rdata;
  logic [1:0]  br_rresp;
  logic        br_rlast;
  logic        br_rvalid,  br_rready;

  logic        aw_is_uart_c;
  logic        ar_is_uart_c;

  // Only intercept UART MMIO in single-core mode (cluster mode has built-in UART16550)
  assign aw_is_uart_c = !USE_CLUSTER_TOP &&
                        (core_awaddr[63:32] == 32'd0) &&
                        ((core_awaddr[31:12] == UART_MMIO_BASE[31:12]) ||
                         (core_awaddr[31:12] == UART_MMIO_ALT_BASE[31:12]));
  assign ar_is_uart_c = !USE_CLUSTER_TOP &&
                        (core_araddr[63:32] == 32'd0) &&
                        ((core_araddr[31:12] == UART_MMIO_BASE[31:12]) ||
                         (core_araddr[31:12] == UART_MMIO_ALT_BASE[31:12]));

  // Local UART MMIO write & read state machines
  typedef enum logic [1:0] {
    UWR_IDLE = 2'd0,
    UWR_DATA = 2'd1,
    UWR_RESP = 2'd2
  } uwr_state_e;

  uwr_state_e            uwr_state_q;
  logic [S_AXI_ID_W-1:0] uwr_id_q;
  logic [8:0]            uwr_word_q;

  logic                  urd_valid_q;
  logic [S_AXI_ID_W-1:0] urd_id_q;
  logic [63:0]           urd_rdata_q;

  // Write path routing: track whether current write stream targets UART or DDR bridge
  logic                  wr_route_active_q;
  logic                  wr_route_uart_q;

  // Read R-channel burst lock so 8-beat DDR bursts never interleave with UART read
  logic                  r_lock_valid_q;
  logic                  r_lock_is_uart_q;

  logic [7:0]            uart_lsr_c;
  assign uart_lsr_c = {1'b0, !uart_tx_full_w, !uart_tx_full_w, 4'b0000, uart_rx_valid_w};

  // AW/W channel handshake multiplexing
  assign br_awvalid   = core_awvalid && !aw_is_uart_c && !wr_route_active_q;
  assign core_awready = !wr_route_active_q &&
                        (aw_is_uart_c ? (uwr_state_q == UWR_IDLE) : br_awready);

  assign br_wvalid    = core_wvalid && wr_route_active_q && !wr_route_uart_q;
  assign core_wready  = wr_route_active_q &&
                        (wr_route_uart_q ? (uwr_state_q == UWR_DATA) : br_wready);

  // B-channel arbitration (UART MMIO priority, single-beat)
  logic b_pick_uart_c;
  assign b_pick_uart_c = (uwr_state_q == UWR_RESP);
  assign core_bvalid   = b_pick_uart_c || br_bvalid;
  assign core_bid      = b_pick_uart_c ? uwr_id_q      : br_bid;
  assign core_bresp    = b_pick_uart_c ? AXI_RESP_OKAY : br_bresp;
  assign br_bready     = core_bready && !b_pick_uart_c;

  // AR channel demux
  assign br_arvalid   = core_arvalid && !ar_is_uart_c;
  assign core_arready = ar_is_uart_c ? !urd_valid_q : br_arready;

  // R-channel burst-locked arbitration
  logic r_sel_uart_c;
  assign r_sel_uart_c = r_lock_valid_q ? r_lock_is_uart_q
                                       : (urd_valid_q ? 1'b1 : 1'b0);

  assign core_rvalid = r_sel_uart_c ? urd_valid_q : br_rvalid;
  assign core_rid    = r_sel_uart_c ? urd_id_q    : br_rid;
  assign core_rdata  = r_sel_uart_c ? urd_rdata_q : br_rdata;
  assign core_rresp  = r_sel_uart_c ? AXI_RESP_OKAY : br_rresp;
  assign core_rlast  = r_sel_uart_c ? 1'b1        : br_rlast;
  assign br_rready   = core_rready && !r_sel_uart_c;

  // UART FIFO pulses in single-core mode
  generate
    if (!USE_CLUSTER_TOP) begin : gen_single_uart_strobes
      assign uart_tx_push_c = (uwr_state_q == UWR_DATA) && core_wvalid && core_wready &&
                              (uwr_word_q == 9'd0) && core_wstrb[0];
      assign uart_tx_data_c = core_wdata[7:0];
      assign uart_rx_pop_c  = core_arvalid && core_arready && ar_is_uart_c &&
                              (core_araddr[11:0] == 12'h000) && uart_rx_valid_w;
    end
  endgenerate

  always_ff @(posedge clk_main_a0 or negedge bridge_rst_n_c) begin : ff_mmio_demux
    if (!bridge_rst_n_c) begin
      uwr_state_q       <= UWR_IDLE;
      uwr_id_q          <= '0;
      uwr_word_q        <= 9'd0;
      urd_valid_q       <= 1'b0;
      urd_id_q          <= '0;
      urd_rdata_q       <= 64'd0;
      wr_route_active_q <= 1'b0;
      wr_route_uart_q   <= 1'b0;
      r_lock_valid_q    <= 1'b0;
      r_lock_is_uart_q  <= 1'b0;
    end else begin
      // Track active write stream until WLAST
      if (core_awvalid && core_awready) begin
        wr_route_active_q <= 1'b1;
        wr_route_uart_q   <= aw_is_uart_c;
      end else if (core_wvalid && core_wready && core_wlast) begin
        wr_route_active_q <= 1'b0;
      end

      // UART write FSM
      case (uwr_state_q)
        UWR_IDLE: begin
          if (core_awvalid && core_awready && aw_is_uart_c) begin
            uwr_id_q    <= core_awid;
            uwr_word_q  <= core_awaddr[11:3];
            uwr_state_q <= UWR_DATA;
          end
        end
        UWR_DATA: begin
          if (core_wvalid && core_wready && core_wlast) begin
            uwr_state_q <= UWR_RESP;
          end
        end
        UWR_RESP: begin
          if (core_bready) begin
            uwr_state_q <= UWR_IDLE;
          end
        end
        default: uwr_state_q <= UWR_IDLE;
      endcase

      // UART read responder
      if (core_arvalid && core_arready && ar_is_uart_c) begin
        urd_valid_q <= 1'b1;
        urd_id_q    <= core_arid;
        if (core_araddr[11:3] == 9'd0) begin
          // Offset 0x000..0x007: byte 0 = RBR, byte 5 = 16550A LSR
          urd_rdata_q <= {16'd0, uart_lsr_c, 32'd0, uart_rx_valid_w ? uart_rx_data_w : 8'd0};
        end else if (core_araddr[11:3] == 9'd2) begin
          // Offset 0x010..0x017: 32-bit reg-shift=2 LSR at 0x014 (byte 4)
          urd_rdata_q <= {24'd0, uart_lsr_c, 32'd0};
        end else begin
          urd_rdata_q <= 64'd0;
        end
      end else if (urd_valid_q && r_sel_uart_c && core_rready) begin
        urd_valid_q <= 1'b0;
      end

      // R-channel burst lock
      if (!r_lock_valid_q) begin
        if (core_rvalid && !(core_rready && core_rlast)) begin
          r_lock_valid_q   <= 1'b1;
          r_lock_is_uart_q <= r_sel_uart_c;
        end
      end else if (core_rvalid && core_rready && core_rlast) begin
        r_lock_valid_q <= 1'b0;
      end
    end
  end

  // =========================================================================
  // 7. 64-bit -> 512-bit AXI4 Bridge (Strict Zero AWLOCK/ARLOCK)
  // =========================================================================
  cl_mosaicrv_axi_bridge #(
      .ADDR_W   (ADDR_W),
      .S_DATA_W (64),
      .M_DATA_W (M_DATA_W),
      .S_ID_W   (S_AXI_ID_W),
      .M_ID_W   (M_AXI_ID_W)
  ) u_axi_bridge (
      .clk_i               (clk_main_a0),
      .rst_ni              (bridge_rst_n_c),
      .s_axi_awid_i        (core_awid),
      .s_axi_awaddr_i      (core_awaddr),
      .s_axi_awlen_i       (core_awlen),
      .s_axi_awsize_i      (core_awsize),
      .s_axi_awburst_i     (core_awburst),
      .s_axi_awlock_i      (core_awlock),
      .s_axi_awcache_i     (core_awcache),
      .s_axi_awprot_i      (core_awprot),
      .s_axi_awqos_i       (core_awqos),
      .s_axi_awvalid_i     (br_awvalid),
      .s_axi_awready_o     (br_awready),
      .s_axi_wdata_i       (core_wdata),
      .s_axi_wstrb_i       (core_wstrb),
      .s_axi_wlast_i       (core_wlast),
      .s_axi_wvalid_i      (br_wvalid),
      .s_axi_wready_o      (br_wready),
      .s_axi_bid_o         (br_bid),
      .s_axi_bresp_o       (br_bresp),
      .s_axi_bvalid_o      (br_bvalid),
      .s_axi_bready_i      (br_bready),
      .s_axi_arid_i        (core_arid),
      .s_axi_araddr_i      (core_araddr),
      .s_axi_arlen_i       (core_arlen),
      .s_axi_arsize_i      (core_arsize),
      .s_axi_arburst_i     (core_arburst),
      .s_axi_arlock_i      (core_arlock),
      .s_axi_arcache_i     (core_arcache),
      .s_axi_arprot_i      (core_arprot),
      .s_axi_arqos_i       (core_arqos),
      .s_axi_arvalid_i     (br_arvalid),
      .s_axi_arready_o     (br_arready),
      .s_axi_rid_o         (br_rid),
      .s_axi_rdata_o       (br_rdata),
      .s_axi_rresp_o       (br_rresp),
      .s_axi_rlast_o       (br_rlast),
      .s_axi_rvalid_o      (br_rvalid),
      .s_axi_rready_i      (br_rready),
      .m_axi_awid_o        (cl_sh_ddr_awid),
      .m_axi_awaddr_o      (cl_sh_ddr_awaddr),
      .m_axi_awlen_o       (cl_sh_ddr_awlen),
      .m_axi_awsize_o      (cl_sh_ddr_awsize),
      .m_axi_awburst_o     (cl_sh_ddr_awburst),
      .m_axi_awlock_o      (cl_sh_ddr_awlock),
      .m_axi_awcache_o     (cl_sh_ddr_awcache),
      .m_axi_awprot_o      (cl_sh_ddr_awprot),
      .m_axi_awqos_o       (cl_sh_ddr_awqos),
      .m_axi_awvalid_o     (cl_sh_ddr_awvalid),
      .m_axi_awready_i     (sh_cl_ddr_awready),
      .m_axi_wdata_o       (cl_sh_ddr_wdata),
      .m_axi_wstrb_o       (cl_sh_ddr_wstrb),
      .m_axi_wlast_o       (cl_sh_ddr_wlast),
      .m_axi_wvalid_o      (cl_sh_ddr_wvalid),
      .m_axi_wready_i      (sh_cl_ddr_wready),
      .m_axi_bid_i         (sh_cl_ddr_bid),
      .m_axi_bresp_i       (sh_cl_ddr_bresp),
      .m_axi_bvalid_i      (sh_cl_ddr_bvalid),
      .m_axi_bready_o      (cl_sh_ddr_bready),
      .m_axi_arid_o        (cl_sh_ddr_arid),
      .m_axi_araddr_o      (cl_sh_ddr_araddr),
      .m_axi_arlen_o       (cl_sh_ddr_arlen),
      .m_axi_arsize_o      (cl_sh_ddr_arsize),
      .m_axi_arburst_o     (cl_sh_ddr_arburst),
      .m_axi_arlock_o      (cl_sh_ddr_arlock),
      .m_axi_arcache_o     (cl_sh_ddr_arcache),
      .m_axi_arprot_o      (cl_sh_ddr_arprot),
      .m_axi_arqos_o       (cl_sh_ddr_arqos),
      .m_axi_arvalid_o     (cl_sh_ddr_arvalid),
      .m_axi_arready_i     (sh_cl_ddr_arready),
      .m_axi_rid_i         (sh_cl_ddr_rid),
      .m_axi_rdata_i       (sh_cl_ddr_rdata),
      .m_axi_rresp_i       (sh_cl_ddr_rresp),
      .m_axi_rlast_i       (sh_cl_ddr_rlast),
      .m_axi_rvalid_i      (sh_cl_ddr_rvalid),
      .m_axi_rready_o      (cl_sh_ddr_rready),
      .inflight_cnt_o      (br_inflight_cnt),
      .axi_err_cnt_o       (br_axi_err_cnt),
      .lock_stripped_cnt_o (br_lock_stripped_cnt),
      .axi_lock_viol_o     (br_axi_lock_viol)
  );

  // =========================================================================
  // 8. Top-Level Status Outputs
  // =========================================================================
  assign cl_status_o = {
      br_inflight_cnt,
      5'd0,
      ocl_pg16k_en,
      wdg_timeout_pulse_w,
      br_axi_lock_viol,
      flr_reset_active_c,
      core_geom_sku_match,
      core_ztso_en,
      core_trap_valid,
      core_priv_mode,
      core_inflight_busy,
      core_wfi_halt
  };
  assign cl_lock_stripped_cnt_o = br_lock_stripped_cnt;

endmodule : cl_mosaicrv

`default_nettype wire
`endif // CL_MOSAICRV_SV_
