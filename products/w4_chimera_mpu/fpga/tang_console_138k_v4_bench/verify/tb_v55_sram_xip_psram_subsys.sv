// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v55_sram_xip_psram_subsys.sv -- Clean Verification Wrappers for W1.5 v5.5
// Track B (`verify/tb_v55_sram_xip_psram.cpp`):
//   1. `tb_v55_xip_psram_wrap`: `tang_xip_cache_prefetch` + dual-CS `tang_spi_flash`
//   2. `tb_v55_hub_subsys_wrap`: `tang_axi4_smart_hub` (`PIPE_SLAVE=0/1`) wired to
//      `SLV0` (`tang_main_sram_axi`) + `SLV1` (`tang_xip_cache_prefetch` + `tang_spi_flash`)
// ============================================================================

`default_nettype none

module tb_v55_xip_psram_wrap (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i,
    input  logic         flush_i,

    // AXI4 Slave (25-bit: [24]=0 Flash CS0#, [24]=1 PSRAM CS1#)
    input  logic         s_axi_arvalid_i,
    output logic         s_axi_arready_o,
    input  logic [24:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,
    input  logic [1:0]   s_axi_arid_i,
    output logic         s_axi_rvalid_o,
    input  logic         s_axi_rready_i,
    output logic [63:0]  s_axi_rdata_o,
    output logic [1:0]   s_axi_rresp_o,
    output logic         s_axi_rlast_o,
    output logic [1:0]   s_axi_rid_o,
    output logic         s_axi_fill256_valid_o,
    output logic [255:0] s_axi_fill256_data_o,

    input  logic         s_axi_awvalid_i,
    output logic         s_axi_awready_o,
    input  logic [24:0]  s_axi_awaddr_i,
    input  logic [1:0]   s_axi_awid_i,
    input  logic         s_axi_wvalid_i,
    output logic         s_axi_wready_o,
    input  logic [63:0]  s_axi_wdata_i,
    input  logic [7:0]   s_axi_wstrb_i,
    output logic         s_axi_bvalid_o,
    input  logic         s_axi_bready_i,
    output logic [1:0]   s_axi_bresp_o,
    output logic [1:0]   s_axi_bid_o,

    // SPI MMIO Port A (Wishbone)
    input  logic         mmio_wb_cyc_i,
    input  logic         mmio_wb_stb_i,
    input  logic         mmio_wb_we_i,
    input  logic [7:0]   mmio_wb_adr_i,
    input  logic [63:0]  mmio_wb_dat_i,
    input  logic [7:0]   mmio_wb_sel_i,
    output logic         mmio_wb_stall_o,
    output logic         mmio_wb_ack_o,
    output logic         mmio_wb_err_o,
    output logic [63:0]  mmio_wb_dat_o,

    // External SPI Pins
    output logic         flash_sck_o,
    output logic         flash_cs_no,
    output logic         psram_cs_no,
    output logic         flash_mosi_o,
    input  logic         flash_miso_i,

    // PMUs & Status
    output logic [63:0]  pmu_hits_o,
    output logic [63:0]  pmu_misses_o,
    output logic [63:0]  pmu_pref_issued_o,
    output logic [63:0]  pmu_pref_hits_o,
    output logic [63:0]  pmu_psram_wb_o,
    output logic         xip_flush_busy_o
);

  logic        xip_cyc, xip_stb, xip_we, xip_cs_sel, xip_abort;
  logic [23:0] xip_adr;
  logic [63:0] xip_wdata, xip_dat;
  logic [7:0]  xip_wstrb;
  logic        xip_ack, xip_err, xip_busy, mmio_active;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0]  qspi_io_o_u, qspi_io_oe_o_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_xip_cache_prefetch #(.LINES(1024)) u_xip (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .clear_ctrs_i          (clear_ctrs_i),
      .flush_i               (flush_i),
      .s_axi_arvalid_i       (s_axi_arvalid_i),
      .s_axi_arready_o       (s_axi_arready_o),
      .s_axi_araddr_i        (s_axi_araddr_i),
      .s_axi_arlen_i         (s_axi_arlen_i),
      .s_axi_arid_i          (s_axi_arid_i),
      .s_axi_rvalid_o        (s_axi_rvalid_o),
      .s_axi_rready_i        (s_axi_rready_i),
      .s_axi_rdata_o         (s_axi_rdata_o),
      .s_axi_rresp_o         (s_axi_rresp_o),
      .s_axi_rlast_o         (s_axi_rlast_o),
      .s_axi_rid_o           (s_axi_rid_o),
      .s_axi_fill256_valid_o (s_axi_fill256_valid_o),
      .s_axi_fill256_data_o  (s_axi_fill256_data_o),
      .s_axi_awvalid_i       (s_axi_awvalid_i),
      .s_axi_awready_o       (s_axi_awready_o),
      .s_axi_awaddr_i        (s_axi_awaddr_i),
      .s_axi_awid_i          (s_axi_awid_i),
      .s_axi_wvalid_i        (s_axi_wvalid_i),
      .s_axi_wready_o        (s_axi_wready_o),
      .s_axi_wdata_i         (s_axi_wdata_i),
      .s_axi_wstrb_i         (s_axi_wstrb_i),
      .s_axi_bvalid_o        (s_axi_bvalid_o),
      .s_axi_bready_i        (s_axi_bready_i),
      .s_axi_bresp_o         (s_axi_bresp_o),
      .s_axi_bid_o           (s_axi_bid_o),
      .spi_mmio_req_i        (mmio_wb_cyc_i && mmio_wb_stb_i),
      .spi_mmio_active_i     (mmio_active),
      .xip_cyc_o             (xip_cyc),
      .xip_stb_o             (xip_stb),
      .xip_we_o              (xip_we),
      .xip_cs_sel_o          (xip_cs_sel),
      .xip_adr_o             (xip_adr),
      .xip_wdata_o           (xip_wdata),
      .xip_wstrb_o           (xip_wstrb),
      .xip_abort_o           (xip_abort),
      .xip_ack_i             (xip_ack),
      .xip_err_i             (xip_err),
      .xip_dat_i             (xip_dat),
      .xip_busy_i            (xip_busy),
      .pmu_hits_o            (pmu_hits_o),
      .pmu_misses_o          (pmu_misses_o),
      .pmu_pref_issued_o     (pmu_pref_issued_o),
      .pmu_pref_hits_o       (pmu_pref_hits_o),
      .pmu_psram_wb_o        (pmu_psram_wb_o),
      .xip_flush_busy_o      (xip_flush_busy_o)
  );

  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1), .ENABLE_QSPI(1'b0)) u_spi (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .wb_cyc_i      (mmio_wb_cyc_i),
      .wb_stb_i      (mmio_wb_stb_i),
      .wb_we_i       (mmio_wb_we_i),
      .wb_adr_i      (mmio_wb_adr_i),
      .wb_dat_i      (mmio_wb_dat_i),
      .wb_sel_i      (mmio_wb_sel_i),
      .wb_stall_o    (mmio_wb_stall_o),
      .wb_ack_o      (mmio_wb_ack_o),
      .wb_err_o      (mmio_wb_err_o),
      .wb_dat_o      (mmio_wb_dat_o),
      .xip_wb_cyc_i  (xip_cyc),
      .xip_wb_stb_i  (xip_stb),
      .xip_wb_we_i   (xip_we),
      .xip_wb_adr_i  (xip_adr),
      .xip_cs_sel_i  (xip_cs_sel),
      .xip_we_i      (xip_we),
      .xip_wdata_i   (xip_wdata),
      .xip_wstrb_i   (xip_wstrb),
      .xip_abort_i   (xip_abort),
      .xip_wb_ack_o  (xip_ack),
      .xip_wb_err_o  (xip_err),
      .xip_wb_dat_o  (xip_dat),
      .xip_busy_o    (xip_busy),
      .mmio_active_o (mmio_active),
      .flash_sck_o   (flash_sck_o),
      .flash_cs_no   (flash_cs_no),
      .psram_cs_no   (psram_cs_no),
      .flash_mosi_o  (flash_mosi_o),
      .flash_miso_i  (flash_miso_i),
      .qspi_io_o     (qspi_io_o_u),
      .qspi_io_oe_o  (qspi_io_oe_o_u),
      .qspi_io_i     (4'd0)
  );
endmodule

module tb_v55_hub_subsys_wrap #(
    parameter bit          PIPE_SLAVE   = 1'b0,
    parameter int unsigned MAIN_SRAM_KB = 64
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i,
    input  logic         xip_flush_i,

    // Master 0: CPU I-Side
    input  logic         m0_arvalid_i,
    output logic         m0_arready_o,
    input  logic [63:0]  m0_araddr_i,
    input  logic [7:0]   m0_arlen_i,
    output logic         m0_rvalid_o,
    input  logic         m0_rready_i,
    output logic [63:0]  m0_rdata_o,
    output logic [1:0]   m0_rresp_o,
    output logic         m0_rlast_o,

    // Master 1: CPU D-Side (R + W + 256-bit Fill Sideband)
    input  logic         m1_arvalid_i,
    output logic         m1_arready_o,
    input  logic [63:0]  m1_araddr_i,
    input  logic [7:0]   m1_arlen_i,
    output logic         m1_rvalid_o,
    input  logic         m1_rready_i,
    output logic [63:0]  m1_rdata_o,
    output logic [1:0]   m1_rresp_o,
    output logic         m1_rlast_o,
    output logic         m1_fill256_valid_o,
    output logic [255:0] m1_fill256_data_o,

    input  logic         m1_awvalid_i,
    output logic         m1_awready_o,
    input  logic [63:0]  m1_awaddr_i,
    input  logic         m1_wvalid_i,
    output logic         m1_wready_o,
    input  logic [63:0]  m1_wdata_i,
    input  logic [7:0]   m1_wstrb_i,
    input  logic         m1_wlast_i,
    output logic         m1_bvalid_o,
    input  logic         m1_bready_i,
    output logic [1:0]   m1_bresp_o,

    // External SPI Pins
    output logic         flash_sck_o,
    output logic         flash_cs_no,
    output logic         psram_cs_no,
    output logic         flash_mosi_o,
    input  logic         flash_miso_i,

    // Telemetry
    output logic [63:0]  sram_pmu_rd_o,
    output logic [63:0]  sram_pmu_wr_o,
    output logic [63:0]  sram_pmu_oob_o,
    output logic [63:0]  xip_pmu_hits_o,
    output logic [63:0]  xip_pmu_misses_o,
    output logic [63:0]  xip_pmu_wb_o,
    output logic         xip_flush_busy_o,
    output logic [63:0]  hub_txn_cnt_o,
    output logic [63:0]  hub_err_cnt_o
);

  logic         s0_arvalid, s0_arready, s0_aruser_dma, s0_rvalid, s0_rready, s0_rlast, s0_fill256_v;
  logic [29:0]  s0_araddr, s0_awaddr;
  logic [7:0]   s0_arlen, s0_wstrb;
  logic [1:0]   s0_arid, s0_rresp, s0_rid, s0_awid, s0_bresp, s0_bid;
  logic [63:0]  s0_rdata, s0_wdata;
  logic [255:0] s0_fill256_d;
  logic         s0_awvalid, s0_awready, s0_wvalid, s0_wready, s0_bvalid, s0_bready;

  logic         s1_arvalid, s1_arready, s1_rvalid, s1_rready, s1_rlast, s1_fill256_v;
  logic [24:0]  s1_araddr, s1_awaddr;
  logic [7:0]   s1_arlen, s1_wstrb;
  logic [1:0]   s1_arid, s1_rresp, s1_rid, s1_awid, s1_bresp, s1_bid;
  logic [63:0]  s1_rdata, s1_wdata;
  logic [255:0] s1_fill256_d;
  logic         s1_awvalid, s1_awready, s1_wvalid, s1_wready, s1_bvalid, s1_bready;

  logic         spi_mmio_req_w, mmio_req_act_w, mmio_we_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  mmio_adr_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]  mmio_dat_w;
  logic [7:0]   mmio_sel_w;
  logic [3:0]   mmio_slv_sel_w;
  logic         fl_stall_w, fl_ack_w, fl_err_w;
  logic [63:0]  fl_dat_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic         m2_arready_u, m2_rvalid_u, m2_rlast_u;
  logic [63:0]  m2_rdata_u, sram_mbist_u, xip_pref_iss_u, xip_pref_hits_u;
  logic [1:0]   m2_rresp_u;
  logic         bram_cyc_u, bram_stb_u, bram_we_u, timeout_u;
  logic [31:0]  bram_adr_u;
  logic [63:0]  bram_dat_u;
  logic [7:0]   bram_sel_u;
  logic [3:0]   qspi_io_u, qspi_oe_u;
  /* verilator lint_on UNUSEDSIGNAL */

  tang_axi4_smart_hub #(
      .PIPE_MASTER    (1'b1),
      .PIPE_MASTER_WR (1'b1),
      .PIPE_SLAVE     (PIPE_SLAVE),
      .AGING_MAX      (16),
      .TIMEOUT_CYCLES (262144)
  ) u_hub (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .clear_ctrs_i       (clear_ctrs_i),
      .m0_arvalid_i       (m0_arvalid_i),
      .m0_arready_o       (m0_arready_o),
      .m0_araddr_i        (m0_araddr_i),
      .m0_arlen_i         (m0_arlen_i),
      .m0_rvalid_o        (m0_rvalid_o),
      .m0_rready_i        (m0_rready_i),
      .m0_rdata_o         (m0_rdata_o),
      .m0_rresp_o         (m0_rresp_o),
      .m0_rlast_o         (m0_rlast_o),
      .m1_arvalid_i       (m1_arvalid_i),
      .m1_arready_o       (m1_arready_o),
      .m1_araddr_i        (m1_araddr_i),
      .m1_arlen_i         (m1_arlen_i),
      .m1_rvalid_o        (m1_rvalid_o),
      .m1_rready_i        (m1_rready_i),
      .m1_rdata_o         (m1_rdata_o),
      .m1_rresp_o         (m1_rresp_o),
      .m1_rlast_o         (m1_rlast_o),
      .m1_fill256_valid_o (m1_fill256_valid_o),
      .m1_fill256_data_o  (m1_fill256_data_o),
      .m1_awvalid_i       (m1_awvalid_i),
      .m1_awready_o       (m1_awready_o),
      .m1_awaddr_i        (m1_awaddr_i),
      .m1_wvalid_i        (m1_wvalid_i),
      .m1_wready_o        (m1_wready_o),
      .m1_wdata_i         (m1_wdata_i),
      .m1_wstrb_i         (m1_wstrb_i),
      .m1_wlast_i         (m1_wlast_i),
      .m1_bvalid_o        (m1_bvalid_o),
      .m1_bready_i        (m1_bready_i),
      .m1_bresp_o         (m1_bresp_o),
      .m2_arvalid_i       (1'b0),
      .m2_arready_o       (m2_arready_u),
      .m2_araddr_i        (64'd0),
      .m2_rvalid_o        (m2_rvalid_u),
      .m2_rready_i        (1'b1),
      .m2_rdata_o         (m2_rdata_u),
      .m2_rresp_o         (m2_rresp_u),
      .m2_rlast_o         (m2_rlast_u),
      .s0_arvalid_o       (s0_arvalid),
      .s0_arready_i       (s0_arready),
      .s0_araddr_o        (s0_araddr),
      .s0_arlen_o         (s0_arlen),
      .s0_arid_o          (s0_arid),
      .s0_aruser_dma_o    (s0_aruser_dma),
      .s0_rvalid_i        (s0_rvalid),
      .s0_rready_o        (s0_rready),
      .s0_rdata_i         (s0_rdata),
      .s0_rresp_i         (s0_rresp),
      .s0_rlast_i         (s0_rlast),
      .s0_rid_i           (s0_rid),
      .s0_fill256_valid_i (s0_fill256_v),
      .s0_fill256_data_i  (s0_fill256_d),
      .s0_awvalid_o       (s0_awvalid),
      .s0_awready_i       (s0_awready),
      .s0_awaddr_o        (s0_awaddr),
      .s0_awid_o          (s0_awid),
      .s0_wvalid_o        (s0_wvalid),
      .s0_wready_i        (s0_wready),
      .s0_wdata_o         (s0_wdata),
      .s0_wstrb_o         (s0_wstrb),
      .s0_bvalid_i        (s0_bvalid),
      .s0_bready_o        (s0_bready),
      .s0_bresp_i         (s0_bresp),
      .s0_bid_i           (s0_bid),
      .s1_arvalid_o       (s1_arvalid),
      .s1_arready_i       (s1_arready),
      .s1_araddr_o        (s1_araddr),
      .s1_arlen_o         (s1_arlen),
      .s1_arid_o          (s1_arid),
      .s1_rvalid_i        (s1_rvalid),
      .s1_rready_o        (s1_rready),
      .s1_rdata_i         (s1_rdata),
      .s1_rresp_i         (s1_rresp),
      .s1_rlast_i         (s1_rlast),
      .s1_rid_i           (s1_rid),
      .s1_fill256_valid_i (s1_fill256_v),
      .s1_fill256_data_i  (s1_fill256_d),
      .s1_awvalid_o       (s1_awvalid),
      .s1_awready_i       (s1_awready),
      .s1_awaddr_o        (s1_awaddr),
      .s1_awid_o          (s1_awid),
      .s1_wvalid_o        (s1_wvalid),
      .s1_wready_i        (s1_wready),
      .s1_wdata_o         (s1_wdata),
      .s1_wstrb_o         (s1_wstrb),
      .s1_bvalid_i        (s1_bvalid),
      .s1_bready_o        (s1_bready),
      .s1_bresp_i         (s1_bresp),
      .s1_bid_i           (s1_bid),
      .bram_wb_cyc_o      (bram_cyc_u),
      .bram_wb_stb_o      (bram_stb_u),
      .bram_wb_we_o       (bram_we_u),
      .bram_wb_adr_o      (bram_adr_u),
      .bram_wb_dat_o      (bram_dat_u),
      .bram_wb_sel_o      (bram_sel_u),
      .bram_wb_ack_i      (1'b0),
      .bram_wb_err_i      (1'b0),
      .bram_wb_dat_i      (64'd0),
      .mmio_req_active_o  (mmio_req_act_w),
      .mmio_we_o          (mmio_we_w),
      .mmio_adr_o         (mmio_adr_w),
      .mmio_dat_o         (mmio_dat_w),
      .mmio_sel_o         (mmio_sel_w),
      .mmio_slv_sel_o     (mmio_slv_sel_w),
      .spi_mmio_req_o     (spi_mmio_req_w),
      .fl_stall_i         (fl_stall_w),
      .clint_ack_i        (1'b0), .clint_dat_i  (64'd0),
      .con_ack_i          (1'b0), .con_err_i    (1'b0), .con_dat_i  (64'd0),
      .lcd_ack_i          (1'b0), .lcd_err_i    (1'b0), .lcd_dat_i  (64'd0),
      .gpio_ack_i         (1'b0), .gpio_err_i   (1'b0), .gpio_dat_i (64'd0),
      .ws_ack_i           (1'b0), .ws_err_i     (1'b0), .ws_dat_i   (64'd0),
      .fl_ack_i           (fl_ack_w), .fl_err_i (fl_err_w), .fl_dat_i (fl_dat_w),
      .l0_mmio_ack_i      (1'b0), .l0_mmio_dat_i(64'd0),
      .perf_txn_cnt_o     (hub_txn_cnt_o),
      .perf_err_cnt_o     (hub_err_cnt_o),
      .timeout_alert_o    (timeout_u)
  );

  tang_main_sram_axi #(.MAIN_SRAM_KB(MAIN_SRAM_KB)) u_sram (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .clear_ctrs_i       (clear_ctrs_i),
      .s_axi_arvalid_i    (s0_arvalid),
      .s_axi_arready_o    (s0_arready),
      .s_axi_araddr_i     (s0_araddr),
      .s_axi_arlen_i      (s0_arlen),
      .s_axi_arid_i       (s0_arid),
      .s_axi_aruser_dma_i (s0_aruser_dma),
      .s_axi_rvalid_o     (s0_rvalid),
      .s_axi_rready_i     (s0_rready),
      .s_axi_rdata_o      (s0_rdata),
      .s_axi_rresp_o      (s0_rresp),
      .s_axi_rlast_o      (s0_rlast),
      .s_axi_rid_o        (s0_rid),
      .s0_fill256_valid_o (s0_fill256_v),
      .s0_fill256_data_o  (s0_fill256_d),
      .s_axi_awvalid_i    (s0_awvalid),
      .s_axi_awready_o    (s0_awready),
      .s_axi_awaddr_i     (s0_awaddr),
      .s_axi_awid_i       (s0_awid),
      .s_axi_wvalid_i     (s0_wvalid),
      .s_axi_wready_o     (s0_wready),
      .s_axi_wdata_i      (s0_wdata),
      .s_axi_wstrb_i      (s0_wstrb),
      .s_axi_bvalid_o     (s0_bvalid),
      .s_axi_bready_i     (s0_bready),
      .s_axi_bresp_o      (s0_bresp),
      .s_axi_bid_o        (s0_bid),
      .pmu_rd_txns_o      (sram_pmu_rd_o),
      .pmu_wr_txns_o      (sram_pmu_wr_o),
      .pmu_oob_errs_o     (sram_pmu_oob_o),
      .mbist_dout_o       (sram_mbist_u)
  );

  logic        xip_cyc, xip_stb, xip_we, xip_cs_sel, xip_abort;
  logic [23:0] xip_adr;
  logic [63:0] xip_wdata, xip_dat;
  logic [7:0]  xip_wstrb;
  logic        xip_ack, xip_err, xip_busy, mmio_active;

  tang_xip_cache_prefetch #(.LINES(1024)) u_xip (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .clear_ctrs_i          (clear_ctrs_i),
      .flush_i               (xip_flush_i),
      .s_axi_arvalid_i       (s1_arvalid),
      .s_axi_arready_o       (s1_arready),
      .s_axi_araddr_i        (s1_araddr),
      .s_axi_arlen_i         (s1_arlen),
      .s_axi_arid_i          (s1_arid),
      .s_axi_rvalid_o        (s1_rvalid),
      .s_axi_rready_i        (s1_rready),
      .s_axi_rdata_o         (s1_rdata),
      .s_axi_rresp_o         (s1_rresp),
      .s_axi_rlast_o         (s1_rlast),
      .s_axi_rid_o           (s1_rid),
      .s_axi_fill256_valid_o (s1_fill256_v),
      .s_axi_fill256_data_o  (s1_fill256_d),
      .s_axi_awvalid_i       (s1_awvalid),
      .s_axi_awready_o       (s1_awready),
      .s_axi_awaddr_i        (s1_awaddr),
      .s_axi_awid_i          (s1_awid),
      .s_axi_wvalid_i        (s1_wvalid),
      .s_axi_wready_o        (s1_wready),
      .s_axi_wdata_i         (s1_wdata),
      .s_axi_wstrb_i         (s1_wstrb),
      .s_axi_bvalid_o        (s1_bvalid),
      .s_axi_bready_i        (s1_bready),
      .s_axi_bresp_o         (s1_bresp),
      .s_axi_bid_o           (s1_bid),
      .spi_mmio_req_i        (spi_mmio_req_w),
      .spi_mmio_active_i     (mmio_active),
      .xip_cyc_o             (xip_cyc),
      .xip_stb_o             (xip_stb),
      .xip_we_o              (xip_we),
      .xip_cs_sel_o          (xip_cs_sel),
      .xip_adr_o             (xip_adr),
      .xip_wdata_o           (xip_wdata),
      .xip_wstrb_o           (xip_wstrb),
      .xip_abort_o           (xip_abort),
      .xip_ack_i             (xip_ack),
      .xip_err_i             (xip_err),
      .xip_dat_i             (xip_dat),
      .xip_busy_i            (xip_busy),
      .pmu_hits_o            (xip_pmu_hits_o),
      .pmu_misses_o          (xip_pmu_misses_o),
      .pmu_pref_issued_o     (xip_pref_iss_u),
      .pmu_pref_hits_o       (xip_pref_hits_u),
      .pmu_psram_wb_o        (xip_pmu_wb_o),
      .xip_flush_busy_o      (xip_flush_busy_o)
  );

  wire fl_wb_sel_c = mmio_req_act_w && (mmio_slv_sel_w == 4'd8);
  tang_spi_flash #(.DEFAULT_HALF_DIV(2), .XIP_HALF_DIV(1), .ENABLE_QSPI(1'b0)) u_spi (
      .clk_i         (clk_i),
      .rst_i         (rst_i),
      .wb_cyc_i      (fl_wb_sel_c),
      .wb_stb_i      (fl_wb_sel_c),
      .wb_we_i       (mmio_we_w),
      .wb_adr_i      (mmio_adr_w[7:0]),
      .wb_dat_i      (mmio_dat_w),
      .wb_sel_i      (mmio_sel_w),
      .wb_stall_o    (fl_stall_w),
      .wb_ack_o      (fl_ack_w),
      .wb_err_o      (fl_err_w),
      .wb_dat_o      (fl_dat_w),
      .xip_wb_cyc_i  (xip_cyc),
      .xip_wb_stb_i  (xip_stb),
      .xip_wb_we_i   (xip_we),
      .xip_wb_adr_i  (xip_adr),
      .xip_cs_sel_i  (xip_cs_sel),
      .xip_we_i      (xip_we),
      .xip_wdata_i   (xip_wdata),
      .xip_wstrb_i   (xip_wstrb),
      .xip_abort_i   (xip_abort),
      .xip_wb_ack_o  (xip_ack),
      .xip_wb_err_o  (xip_err),
      .xip_wb_dat_o  (xip_dat),
      .xip_busy_o    (xip_busy),
      .mmio_active_o (mmio_active),
      .flash_sck_o   (flash_sck_o),
      .flash_cs_no   (flash_cs_no),
      .psram_cs_no   (psram_cs_no),
      .flash_mosi_o  (flash_mosi_o),
      .flash_miso_i  (flash_miso_i),
      .qspi_io_o     (qspi_io_u),
      .qspi_io_oe_o  (qspi_oe_u),
      .qspi_io_i     (4'd0)
  );
endmodule

`default_nettype wire
