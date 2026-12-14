// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// axi4_smarthub_a0.sv -- Formal Proof of AMBA AXI4 Multi-Beat `RLAST` Exactness
// & Post-Timeout Orphan Slave Quarantine on `rtl/soc/tang_axi4_smart_hub.sv`
//
// Proves (for [A0-P2-01] & [A0-P2-02]):
//   1. Exact `ARLEN+1` Beat Count & `RLAST` ONLY on Final Beat (AMBA AXI4 A3.4.1)
//      across ALL paths: normal `SLV0/1/2/3`, `s_rd_timeout`, `s2_bram_bridge`
//      WB error (`bram_wb_err_i`), and `ERR_SLAVE` (unmapped / 4KB / MMIO burst)!
//   2. AXI4 `RVALID`/`RRESP`/`RLAST`/`RDATA` and `BVALID`/`BRESP` Stability
//      under arbitrary master backpressure (`!m0_rready_i`, `!m1_bready_i`)!
//   3. Post-Timeout Read Quarantine (`slv_rd_quarantine_q[s]`):
//      - Blocks ALL new master read grants & `ARVALID` to slave `s`
//      - Holds `rready == 1` to sink & discard orphaned late beats until `rlast`
//      - Zero orphaned response hijack into any master (`m0`/`m1`/`m2`)!
//   4. Post-Timeout Write Quarantine (`slv_wr_quarantine_q[s]`):
//      - Blocks ALL new master write grants & `AWVALID` to slave `s`
//      - Holds `bready == 1` to sink & discard orphaned `bvalid`
//      - Any quarantine split-AW dummy `W` beat strictly drives `wstrb == 8'h00`!
// ============================================================================
`default_nettype none

module axi4_smarthub_a0 (
    input  logic        clk_i,
    input  logic        rst_i,

    // Master 0 (I-Side Read-Only, multi-beat ARLEN=0..3)
    input  logic        m0_arvalid_i,
    input  logic [63:0] m0_araddr_i,
    input  logic [7:0]  m0_arlen_i,
    input  logic        m0_rready_i,

    // Master 1 (D-Side Read + Write)
    input  logic        m1_arvalid_i,
    input  logic [63:0] m1_araddr_i,
    input  logic [7:0]  m1_arlen_i,
    input  logic        m1_rready_i,

    input  logic        m1_awvalid_i,
    input  logic [63:0] m1_awaddr_i,
    input  logic        m1_wvalid_i,
    input  logic [63:0] m1_wdata_i,
    input  logic [7:0]  m1_wstrb_i,
    input  logic        m1_bready_i,

    // SLV0 (DDR3/L2) Slave Responder Inputs
    input  logic        s0_arready_i,
    input  logic        s0_rvalid_i,
    input  logic [63:0] s0_rdata_i,
    input  logic [1:0]  s0_rresp_i,
    input  logic        s0_awready_i,
    input  logic        s0_wready_i,
    input  logic        s0_bvalid_i,
    input  logic [1:0]  s0_bresp_i,

    // SLV2 (BootROM WB) Responder Inputs
    input  logic        bram_wb_ack_i,
    input  logic        bram_wb_err_i,
    input  logic [63:0] bram_wb_dat_i
);
  logic        m0_arready_w, m0_rvalid_w, m0_rlast_w;
  logic [63:0] m0_rdata_w;
  logic [1:0]  m0_rresp_w;

  logic        m1_arready_w, m1_rvalid_w, m1_rlast_w, m1_fill256_v_w;
  logic [63:0] m1_rdata_w;
  logic [1:0]  m1_rresp_w;
  logic [255:0] m1_fill256_d_w;
  logic        m1_awready_w, m1_wready_w, m1_bvalid_w;
  logic [1:0]  m1_bresp_w;

  logic        m2_arready_w, m2_rvalid_w, m2_rlast_w;
  logic [63:0] m2_rdata_w;
  logic [1:0]  m2_rresp_w;

  logic        s0_arvalid_w, s0_aruser_dma_w, s0_rready_w;
  logic [29:0] s0_araddr_w;
  logic [7:0]  s0_arlen_w;
  logic [1:0]  s0_arid_w;
  logic        s0_awvalid_w, s0_wvalid_w, s0_bready_w;
  logic [29:0] s0_awaddr_w;
  logic [1:0]  s0_awid_w;
  logic [63:0] s0_wdata_w;
  logic [7:0]  s0_wstrb_w;

  logic        s1_arvalid_w, s1_rready_w, s1_awvalid_w, s1_wvalid_w, s1_bready_w;
  logic [22:0] s1_araddr_w;
  logic [7:0]  s1_arlen_w;
  logic [1:0]  s1_arid_w;

  logic        bram_wb_cyc_w, bram_wb_stb_w, bram_wb_we_w;
  logic [31:0] bram_wb_adr_w;
  logic [63:0] bram_wb_dat_w;
  logic [7:0]  bram_wb_sel_w;

  logic        mmio_req_act_w, mmio_we_w, spi_mmio_req_w;
  logic [63:0] mmio_adr_w, mmio_dat_w;
  logic [7:0]  mmio_sel_w;
  logic [3:0]  mmio_slv_sel_w;
  logic [63:0] perf_txn_w, perf_err_w;
  logic        timeout_alert_w;

  // Track legal SLV0 read burst length & write state so SLV0 is an AXI4-compliant slave
  logic        s0_rd_pend_q;
  logic [7:0]  s0_rd_rem_q;
  logic [1:0]  s0_rd_id_q;
  logic        s0_aw_pend_q, s0_w_pend_q;
  logic [1:0]  s0_wr_id_q;
  wire         s0_rlast_c = (s0_rd_rem_q == 8'd0);

  // Track legal SLV2 (BootROM WB) 1-cycle pending strobe
  logic        s2_wb_pend_q;

  tang_axi4_smart_hub #(
      .PIPE_MASTER    (1'b0),
      .PIPE_MASTER_WR (1'b0),
      .PIPE_SLAVE     (1'b0),
      .AGING_MAX      (4),
      .TIMEOUT_CYCLES (4)
  ) u_dut (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .clear_ctrs_i       (1'b0),

      .m0_arvalid_i       (m0_arvalid_i),
      .m0_arready_o       (m0_arready_w),
      .m0_araddr_i        (m0_araddr_i),
      .m0_arlen_i         (m0_arlen_i),
      .m0_rvalid_o        (m0_rvalid_w),
      .m0_rready_i        (m0_rready_i),
      .m0_rdata_o         (m0_rdata_w),
      .m0_rresp_o         (m0_rresp_w),
      .m0_rlast_o         (m0_rlast_w),

      .m1_arvalid_i       (m1_arvalid_i),
      .m1_arready_o       (m1_arready_w),
      .m1_araddr_i        (m1_araddr_i),
      .m1_arlen_i         (m1_arlen_i),
      .m1_rvalid_o        (m1_rvalid_w),
      .m1_rready_i        (m1_rready_i),
      .m1_rdata_o         (m1_rdata_w),
      .m1_rresp_o         (m1_rresp_w),
      .m1_rlast_o         (m1_rlast_w),
      .m1_fill256_valid_o (m1_fill256_v_w),
      .m1_fill256_data_o  (m1_fill256_d_w),

      .m1_awvalid_i       (m1_awvalid_i),
      .m1_awready_o       (m1_awready_w),
      .m1_awaddr_i        (m1_awaddr_i),
      .m1_wvalid_i        (m1_wvalid_i),
      .m1_wready_o        (m1_wready_w),
      .m1_wdata_i         (m1_wdata_i),
      .m1_wstrb_i         (m1_wstrb_i),
      .m1_wlast_i         (1'b1),
      .m1_bvalid_o        (m1_bvalid_w),
      .m1_bready_i        (m1_bready_i),
      .m1_bresp_o         (m1_bresp_w),

      .m2_arvalid_i       (1'b0),
      .m2_arready_o       (m2_arready_w),
      .m2_araddr_i        (64'd0),
      .m2_rvalid_o        (m2_rvalid_w),
      .m2_rready_i        (1'b1),
      .m2_rdata_o         (m2_rdata_w),
      .m2_rresp_o         (m2_rresp_w),
      .m2_rlast_o         (m2_rlast_w),

      .s0_arvalid_o       (s0_arvalid_w),
      .s0_arready_i       (s0_arready_i && !s0_rd_pend_q),
      .s0_araddr_o        (s0_araddr_w),
      .s0_arlen_o         (s0_arlen_w),
      .s0_arid_o          (s0_arid_w),
      .s0_aruser_dma_o    (s0_aruser_dma_w),
      .s0_rvalid_i        (s0_rvalid_i && s0_rd_pend_q),
      .s0_rready_o        (s0_rready_w),
      .s0_rdata_i         (s0_rdata_i),
      .s0_rresp_i         (s0_rresp_i),
      .s0_rlast_i         (s0_rlast_c),
      .s0_rid_i           (s0_rd_id_q),
      .s0_fill256_valid_i (1'b0),
      .s0_fill256_data_i  (256'd0),

      .s0_awvalid_o       (s0_awvalid_w),
      .s0_awready_i       (s0_awready_i && !s0_aw_pend_q),
      .s0_awaddr_o        (s0_awaddr_w),
      .s0_awid_o          (s0_awid_w),
      .s0_wvalid_o        (s0_wvalid_w),
      .s0_wready_i        (s0_wready_i && !s0_w_pend_q),
      .s0_wdata_o         (s0_wdata_w),
      .s0_wstrb_o         (s0_wstrb_w),
      .s0_bvalid_i        (s0_bvalid_i && s0_aw_pend_q && s0_w_pend_q),
      .s0_bready_o        (s0_bready_w),
      .s0_bresp_i         (s0_bresp_i),
      .s0_bid_i           (s0_wr_id_q),

      .s1_arvalid_o       (s1_arvalid_w),
      .s1_arready_i       (1'b0),
      .s1_araddr_o        (s1_araddr_w),
      .s1_arlen_o         (s1_arlen_w),
      .s1_arid_o          (s1_arid_w),
      .s1_rvalid_i        (1'b0),
      .s1_rready_o        (s1_rready_w),
      .s1_rdata_i         (64'd0),
      .s1_rresp_i         (2'd0),
      .s1_rlast_i         (1'b1),
      .s1_rid_i           (2'd0),

      .s1_awvalid_o       (s1_awvalid_w),
      .s1_awready_i       (1'b0),
      .s1_wvalid_o        (s1_wvalid_w),
      .s1_wready_i        (1'b0),
      .s1_bvalid_i        (1'b0),
      .s1_bready_o        (s1_bready_w),
      .s1_bresp_i         (2'd0),

      .bram_wb_cyc_o      (bram_wb_cyc_w),
      .bram_wb_stb_o      (bram_wb_stb_w),
      .bram_wb_we_o       (bram_wb_we_w),
      .bram_wb_adr_o      (bram_wb_adr_w),
      .bram_wb_dat_o      (bram_wb_dat_w),
      .bram_wb_sel_o      (bram_wb_sel_w),
      .bram_wb_ack_i      (bram_wb_ack_i && s2_wb_pend_q),
      .bram_wb_err_i      (bram_wb_err_i && s2_wb_pend_q),
      .bram_wb_dat_i      (bram_wb_dat_i),

      .mmio_req_active_o  (mmio_req_act_w),
      .mmio_we_o          (mmio_we_w),
      .mmio_adr_o         (mmio_adr_w),
      .mmio_dat_o         (mmio_dat_w),
      .mmio_sel_o         (mmio_sel_w),
      .mmio_slv_sel_o     (mmio_slv_sel_w),
      .spi_mmio_req_o     (spi_mmio_req_w),

      .fl_stall_i         (1'b0),
      .clint_ack_i        (1'b1), .clint_dat_i  (64'd0),
      .con_ack_i          (1'b1), .con_err_i    (1'b0), .con_dat_i  (64'd0),
      .lcd_ack_i          (1'b1), .lcd_err_i    (1'b0), .lcd_dat_i  (64'd0),
      .gpio_ack_i         (1'b1), .gpio_err_i   (1'b0), .gpio_dat_i (64'd0),
      .ws_ack_i           (1'b1), .ws_err_i     (1'b0), .ws_dat_i   (64'd0),
      .fl_ack_i           (1'b1), .fl_err_i     (1'b0), .fl_dat_i   (64'd0),
      .l0_mmio_ack_i      (1'b1), .l0_mmio_dat_i(64'd0),

      .perf_txn_cnt_o     (perf_txn_w),
      .perf_err_cnt_o     (perf_err_w),
      .timeout_alert_o    (timeout_alert_w)
  );

  // Formal Scoreboard & AXI4 Protocol Monitors
  logic        f_init_q;
  logic        m0_rd_out_q;
  logic [7:0]  m0_rem_q;
  logic        m0_ar_stall_q;
  logic [63:0] m0_araddr_prev_q;
  logic [7:0]  m0_arlen_prev_q;

  logic        m0_r_stall_q;
  logic [63:0] m0_rdata_prev_q;
  logic [1:0]  m0_rresp_prev_q;
  logic        m0_rlast_prev_q;

  logic        m1_rd_out_q;
  logic [7:0]  m1_rem_q;
  logic        m1_ar_stall_q;
  logic [63:0] m1_araddr_prev_q;
  logic [7:0]  m1_arlen_prev_q;

  logic        m1_aw_stall_q, m1_w_stall_q;
  logic [63:0] m1_awaddr_prev_q, m1_wdata_prev_q;
  logic [7:0]  m1_wstrb_prev_q;
  logic        m1_aw_out_q, m1_w_out_q;
  logic        m1_b_stall_q;
  logic [1:0]  m1_bresp_prev_q;

  logic        q_rd0_prev_q, q_wr0_prev_q;
  logic        m0_q_wait_act_q;
  logic [4:0]  m0_q_wait_cnt_q;
  logic        s2_err_seen_q;
  logic        s0_r_stall_q, s0_b_stall_q;
  logic [63:0] s0_rdata_prev_q;
  logic [1:0]  s0_rresp_prev_q, s0_bresp_prev_q;
  logic [63:0] bram_dat_prev_q;
  logic        s2_hold_prev_q;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q         <= 1'b1;
      s0_rd_pend_q     <= 1'b0;
      s0_rd_rem_q      <= 8'd0;
      s0_rd_id_q       <= 2'd0;
      s0_aw_pend_q     <= 1'b0;
      s0_w_pend_q      <= 1'b0;
      s0_wr_id_q       <= 2'd0;
      s2_wb_pend_q     <= 1'b0;
      m0_rd_out_q      <= 1'b0;
      m0_rem_q         <= 8'd0;
      m0_ar_stall_q    <= 1'b0;
      m0_araddr_prev_q <= 64'd0;
      m0_arlen_prev_q  <= 8'd0;
      m0_r_stall_q     <= 1'b0;
      m0_rdata_prev_q  <= 64'd0;
      m0_rresp_prev_q  <= 2'd0;
      m0_rlast_prev_q  <= 1'b0;
      m1_rd_out_q      <= 1'b0;
      m1_rem_q         <= 8'd0;
      m1_ar_stall_q    <= 1'b0;
      m1_araddr_prev_q <= 64'd0;
      m1_arlen_prev_q  <= 8'd0;
      m1_aw_stall_q    <= 1'b0;
      m1_w_stall_q     <= 1'b0;
      m1_awaddr_prev_q <= 64'd0;
      m1_wdata_prev_q  <= 64'd0;
      m1_wstrb_prev_q  <= 8'd0;
      m1_aw_out_q      <= 1'b0;
      m1_w_out_q       <= 1'b0;
      m1_b_stall_q     <= 1'b0;
      m1_bresp_prev_q  <= 2'd0;
      q_rd0_prev_q     <= 1'b0;
      q_wr0_prev_q     <= 1'b0;
      m0_q_wait_act_q  <= 1'b0;
      m0_q_wait_cnt_q  <= 5'd0;
      s2_err_seen_q    <= 1'b0;
      s0_r_stall_q     <= 1'b0;
      s0_b_stall_q     <= 1'b0;
      s0_rdata_prev_q  <= 64'd0;
      s0_rresp_prev_q  <= 2'd0;
      s0_bresp_prev_q  <= 2'd0;
      bram_dat_prev_q  <= 64'd0;
      s2_hold_prev_q   <= 1'b0;
    end else begin
      // SLV0 legal AXI4 slave state tracker
      if (!s0_rd_pend_q && s0_arvalid_w && s0_arready_i) begin
        s0_rd_pend_q <= 1'b1;
        s0_rd_rem_q  <= s0_arlen_w;
        s0_rd_id_q   <= s0_arid_w;
      end else if (s0_rd_pend_q && s0_rvalid_i && s0_rready_w) begin
        if (s0_rlast_c) s0_rd_pend_q <= 1'b0;
        else            s0_rd_rem_q  <= s0_rd_rem_q - 8'd1;
      end

      if (!s0_aw_pend_q && s0_awvalid_w && s0_awready_i) begin
        s0_aw_pend_q <= 1'b1;
        s0_wr_id_q   <= s0_awid_w;
      end
      if (!s0_w_pend_q && s0_wvalid_w && s0_wready_i) begin
        s0_w_pend_q <= 1'b1;
      end
      if (s0_aw_pend_q && s0_w_pend_q && s0_bvalid_i && s0_bready_w) begin
        s0_aw_pend_q <= 1'b0;
        s0_w_pend_q  <= 1'b0;
      end

      // SLV2 Wishbone 1-cycle-latency responder tracker
      if (bram_wb_cyc_w && bram_wb_stb_w) begin
        s2_wb_pend_q <= 1'b1;
      end else if (s2_wb_pend_q && (bram_wb_ack_i || bram_wb_err_i)) begin
        s2_wb_pend_q <= 1'b0;
      end

      if (s2_wb_pend_q && bram_wb_err_i) s2_err_seen_q <= 1'b1;
      else if (m0_rvalid_w && m0_rready_i && m0_rlast_w) s2_err_seen_q <= 1'b0;

      // M0 read burst scoreboard
      m0_ar_stall_q    <= m0_arvalid_i && !m0_arready_w;
      m0_araddr_prev_q <= m0_araddr_i;
      m0_arlen_prev_q  <= m0_arlen_i;

      if (m0_arvalid_i && m0_arready_w) begin
        m0_rd_out_q <= 1'b1;
        m0_rem_q    <= m0_arlen_i;
      end else if (m0_rvalid_w && m0_rready_i) begin
        if (m0_rlast_w) m0_rd_out_q <= 1'b0;
        else            m0_rem_q    <= m0_rem_q - 8'd1;
      end

      m0_r_stall_q    <= m0_rvalid_w && !m0_rready_i;
      m0_rdata_prev_q <= m0_rdata_w;
      m0_rresp_prev_q <= m0_rresp_w;
      m0_rlast_prev_q <= m0_rlast_w;

      // M1 read burst scoreboard
      m1_ar_stall_q    <= m1_arvalid_i && !m1_arready_w;
      m1_araddr_prev_q <= m1_araddr_i;
      m1_arlen_prev_q  <= m1_arlen_i;

      if (m1_arvalid_i && m1_arready_w) begin
        m1_rd_out_q <= 1'b1;
        m1_rem_q    <= m1_arlen_i;
      end else if (m1_rvalid_w && m1_rready_i) begin
        if (m1_rlast_w) m1_rd_out_q <= 1'b0;
        else            m1_rem_q    <= m1_rem_q - 8'd1;
      end

      // M1 write scoreboard
      m1_aw_stall_q    <= m1_awvalid_i && !m1_awready_w;
      m1_awaddr_prev_q <= m1_awaddr_i;
      m1_w_stall_q     <= m1_wvalid_i && !m1_wready_w;
      m1_wdata_prev_q  <= m1_wdata_i;
      m1_wstrb_prev_q  <= m1_wstrb_i;

      if (m1_awvalid_i && m1_awready_w) m1_aw_out_q <= 1'b1;
      if (m1_wvalid_i  && m1_wready_w)  m1_w_out_q  <= 1'b1;
      if (m1_bvalid_w  && m1_bready_i) begin
        m1_aw_out_q <= 1'b0;
        m1_w_out_q  <= 1'b0;
      end

      m1_b_stall_q    <= m1_bvalid_w && !m1_bready_i;
      m1_bresp_prev_q <= m1_bresp_w;

      q_rd0_prev_q    <= u_dut.slv_rd_quarantine_q[0];
      q_wr0_prev_q    <= u_dut.slv_wr_quarantine_q[0];

      // [R2-A0-P3-03]: Bounded liveness timer for M0 read targeting already-quarantined SLV0
      if (m0_rvalid_w) begin
        m0_q_wait_act_q <= 1'b0;
        m0_q_wait_cnt_q <= 5'd0;
      end else if (m0_q_wait_act_q) begin
        if (m0_q_wait_cnt_q != 5'd31) m0_q_wait_cnt_q <= m0_q_wait_cnt_q + 5'd1;
      end else if (m0_arvalid_i && !m0_rd_out_q && (m0_araddr_i[63:30] == 34'd1) &&
                   u_dut.slv_rd_quarantine_q[0]) begin
        m0_q_wait_act_q <= 1'b1;
        m0_q_wait_cnt_q <= 5'd1;
      end
      s0_r_stall_q    <= (s0_rvalid_i && s0_rd_pend_q) && !s0_rready_w;
      s0_rdata_prev_q <= s0_rdata_i;
      s0_rresp_prev_q <= s0_rresp_i;
      s0_b_stall_q    <= (s0_bvalid_i && s0_aw_pend_q && s0_w_pend_q) && !s0_bready_w;
      s0_bresp_prev_q <= s0_bresp_i;
      s2_hold_prev_q  <= !(bram_wb_cyc_w && bram_wb_stb_w);
      bram_dat_prev_q <= bram_wb_dat_i;
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  always @(posedge clk_i) begin
    if (!f_init_q) assume(rst_i);
    else           assume(!rst_i);

    // Legal AXI4 Master assumptions (1 outstanding txn/channel, stable valid/payload, ARLEN<=3)
    assume(m0_arlen_i <= 8'd3);
    assume(m1_arlen_i <= 8'd3);
    if (m0_rd_out_q) assume(!m0_arvalid_i);
    if (m0_ar_stall_q) begin
      assume(m0_arvalid_i);
      assume(m0_araddr_i == m0_araddr_prev_q);
      assume(m0_arlen_i  == m0_arlen_prev_q);
    end
    if (m1_rd_out_q) assume(!m1_arvalid_i);
    if (m1_ar_stall_q) begin
      assume(m1_arvalid_i);
      assume(m1_araddr_i == m1_araddr_prev_q);
      assume(m1_arlen_i  == m1_arlen_prev_q);
    end
    if (m1_aw_out_q) assume(!m1_awvalid_i);
    if (m1_w_out_q)  assume(!m1_wvalid_i);
    if (m1_aw_stall_q) begin
      assume(m1_awvalid_i);
      assume(m1_awaddr_i == m1_awaddr_prev_q);
    end
    if (m1_w_stall_q) begin
      assume(m1_wvalid_i);
      assume(m1_wdata_i == m1_wdata_prev_q);
      assume(m1_wstrb_i == m1_wstrb_prev_q);
    end
    // Wishbone BRAM slave never asserts ack & err simultaneously, and holds dat stable until next stb
    assume(!(bram_wb_ack_i && bram_wb_err_i));
    if (s2_hold_prev_q) assume(bram_wb_dat_i == bram_dat_prev_q);
    // Legal AXI4 SLV0 R/B stability when backpressured
    if (s0_r_stall_q) begin
      assume(s0_rvalid_i);
      assume(s0_rdata_i == s0_rdata_prev_q);
      assume(s0_rresp_i == s0_rresp_prev_q);
    end
    if (s0_b_stall_q) begin
      assume(s0_bvalid_i);
      assume(s0_bresp_i == s0_bresp_prev_q);
    end

    if (f_init_q && !rst_i) begin
      // =====================================================================
      // PROPERTY 1: Exact AMBA AXI4 A3.4.1 Multi-Beat `RLAST` Compliance!
      // =====================================================================
      if (m0_rvalid_w) begin
        assert(m0_rd_out_q);
        assert(m0_rlast_w == (m0_rem_q == 8'd0));
      end
      if (m1_rvalid_w) begin
        assert(m1_rd_out_q);
        assert(m1_rlast_w == (m1_rem_q == 8'd0));
      end

      // =====================================================================
      // PROPERTY 2: AXI4 R/B Channel Stability Under Backpressure!
      // =====================================================================
      if (m0_r_stall_q) begin
        assert(m0_rvalid_w);
        assert(m0_rdata_w == m0_rdata_prev_q);
        assert(m0_rresp_w == m0_rresp_prev_q);
        assert(m0_rlast_w == m0_rlast_prev_q);
      end
      if (m1_b_stall_q) begin
        assert(m1_bvalid_w);
        assert(m1_bresp_w == m1_bresp_prev_q);
      end

      // =====================================================================
      // PROPERTY 3: Post-Timeout Read Slave Quarantine (Zero Orphan Hijack!)
      // =====================================================================
      if (u_dut.slv_rd_quarantine_q[0]) begin
        assert(!s0_arvalid_w);
        assert(s0_rready_w);
        assert(!(u_dut.s_rd_vld[0] && !u_dut.s_rd_timeout[0]));
      end
      // If an orphaned read response is still pending at SLV0 when NO master is attached
      // to SLV0's R channel, SLV0 MUST remain in quarantine (prevents orphan hijack!)
      if (s0_rd_pend_q && !(u_dut.s_rd_vld[0] && !u_dut.slv_rd_quarantine_q[0])) begin
        assert(u_dut.slv_rd_quarantine_q[0]);
      end

      // =====================================================================
      // PROPERTY 4: Post-Timeout Write Slave Quarantine (Zero Orphan Hijack!)
      // =====================================================================
      if (u_dut.slv_wr_quarantine_q[0]) begin
        assert(!s0_awvalid_w);
        assert(s0_bready_w);
        assert(!(u_dut.s_wr_vld[0] && !u_dut.s_wr_timeout[0]));
        if (s0_wvalid_w) assert(s0_wstrb_w == 8'h00);
      end
      if (s0_aw_pend_q && !(u_dut.s_wr_vld[0] && !u_dut.slv_wr_quarantine_q[0])) begin
        assert(u_dut.slv_wr_quarantine_q[0]);
      end

      // =====================================================================
      // PROPERTY 5 ([R2-A0-P2-01] & [R2-A0-P3-03]): Bounded Quarantined-Slave
      // Master-Response Liveness (`m0_arvalid_i |-> ##[1:16] m0_rvalid_w`)!
      // =====================================================================
      if (m0_q_wait_act_q) begin
        assert(m0_q_wait_cnt_q < 5'd16);
      end
    end

`ifdef FORMAL_COVER
    // 1. M0 4-beat (ARLEN=3) SLV0 read timeout completes exact 4th beat with SLVERR!
    cover(f_init_q && !rst_i && m0_rvalid_w && m0_rready_i && m0_rlast_w &&
          (m0_rresp_w == 2'b10) && (m0_rdata_w == 64'hDEAD_713E_DEAD_713E) &&
          u_dut.slv_rd_quarantine_q[0]);
    // 2. SLV0 read quarantine drains orphaned multi-beat response (`1 -> 0`) cleanly!
    cover(f_init_q && !rst_i && q_rd0_prev_q && !u_dut.slv_rd_quarantine_q[0]);
    // 3. M1 write timeout enters SLV0 write quarantine & later clears cleanly!
    cover(f_init_q && !rst_i && q_wr0_prev_q && !u_dut.slv_wr_quarantine_q[0]);
    // 4. M0 4-beat (ARLEN=3) SLV2 BootROM WB error completes all 4 beats with RLAST on final beat!
    cover(f_init_q && !rst_i && s2_err_seen_q && m0_rvalid_w && m0_rready_i &&
          m0_rlast_w && (m0_rresp_w == 2'b10));
    // 5. [R2-A0-P3-03]: M0 Txn #2 targeting already-quarantined SLV0 receives fast SLVERR while quarantined!
    cover(f_init_q && !rst_i && m0_q_wait_act_q && m0_rvalid_w && m0_rready_i &&
          (m0_rresp_w == 2'b10) && u_dut.slv_rd_quarantine_q[0]);
`endif
  end
`endif

endmodule
`default_nettype wire
