// SPDX-License-Identifier: Apache-2.0
// Formal k-induction proof of P1-CORE-03b (AXI4 exclusive write EXOKAY vs OKAY
// vs SLVERR/DECERR propagation) and bounded CACHEABLE_END hygiene on the
// production `w4_chimera_mpu_axi4_bridge`.
`default_nettype none

module w26_cluster_axi4_excl (
    input logic        clk_i,
    input logic        rst_i,
    input logic        imem_req_valid_i,
    input logic [63:0] imem_req_addr_i,
    input logic [2:0]  imem_req_size_i,
    input logic [1:0]  imem_req_id_i,
    input logic [6:0]  imem_req_epoch_i,
    input logic        imem_rsp_ready_i,
    input logic        dmem_req_valid_i,
    input logic        dmem_req_we_i,
    input logic [63:0] dmem_req_addr_i,
    input logic [2:0]  dmem_req_size_i,
    input logic [7:0]  dmem_req_wstrb_i,
    input logic [63:0] dmem_req_wdata_i,
    input logic        dmem_req_amo_i,
    input logic [3:0]  dmem_req_amo_op_i,
    input logic        dmem_req_aq_i,
    input logic        dmem_req_rl_i,
    input logic [1:0]  dmem_req_pbmt_i,
    input logic        dmem_rsp_ready_i,
    input logic        m_axi_awready_i,
    input logic        m_axi_wready_i,
    input logic [3:0]  m_axi_bid_i,
    input logic [1:0]  m_axi_bresp_i,
    input logic        m_axi_bvalid_i,
    input logic        m_axi_arready_i,
    input logic [3:0]  m_axi_rid_i,
    input logic [63:0] m_axi_rdata_i,
    input logic [1:0]  m_axi_rresp_i,
    input logic        m_axi_rlast_i,
    input logic        m_axi_rvalid_i
);
  logic        imem_req_ready_o, imem_rsp_valid_o, imem_rsp_fault_o;
  logic [63:0] imem_rsp_rdata_o;
  logic [1:0]  imem_rsp_id_o;
  logic [6:0]  imem_rsp_epoch_o;
  logic [2:0]  imem_rsp_len_o;
  logic        dmem_req_ready_o, dmem_rsp_valid_o, dmem_rsp_fault_o;
  logic [63:0] dmem_rsp_rdata_o;

  logic [3:0]  m_axi_awid_o, m_axi_awcache_o, m_axi_awqos_o;
  logic [63:0] m_axi_awaddr_o, m_axi_wdata_o;
  logic [7:0]  m_axi_awlen_o, m_axi_wstrb_o;
  logic [2:0]  m_axi_awsize_o, m_axi_awprot_o;
  logic [1:0]  m_axi_awburst_o;
  logic        m_axi_awlock_o, m_axi_awvalid_o, m_axi_wlast_o, m_axi_wvalid_o, m_axi_bready_o;

  logic [3:0]  m_axi_arid_o, m_axi_arcache_o, m_axi_arqos_o;
  logic [63:0] m_axi_araddr_o;
  logic [7:0]  m_axi_arlen_o;
  logic [2:0]  m_axi_arsize_o, m_axi_arprot_o;
  logic [1:0]  m_axi_arburst_o;
  logic        m_axi_arlock_o, m_axi_arvalid_o, m_axi_rready_o;

  logic [1:0]  f_im_state_o, f_dm_rd_state_o;
  logic [2:0]  f_wr_state_o;
  logic        f_ar_valid_o, f_ar_is_imem_o;
  logic        f_im_ar_pending_o, f_dm_ar_pending_o;
  logic        f_im_ar_burst_o, f_dm_ar_burst_o;
  logic        f_im_axi_rd_busy_o, f_dm_axi_rd_busy_o;
  logic        f_im_axi_burst_o, f_dm_axi_burst_o;
  logic [2:0]  f_im_axi_beat_o, f_dm_axi_beat_o;
  logic        f_im_lbuf_valid_o, f_dm_lbuf_valid_o;
  logic [7:0]  f_im_lbuf_beat_v_o, f_dm_lbuf_beat_v_o;
  logic        f_aw_pending_o, f_w_pending_o;
  logic [2:0]  f_wr_len_o, f_w_beat_o;
  logic [3:0]  f_wr_cnt_o, f_wr_rsp_rem_o;
  logic        f_im_split_o, f_im_beat2_o;
  logic [2:0]  f_im_addr_low_o, f_im_size_o;
  logic [15:0] f_im_rsp_lo16_o;
  logic [1:0]  f_im_id_o;
  logic [6:0]  f_im_epoch_o;
  logic        f_im_rsp_fault_o, f_dm_rsp_fault_o, f_wr_rsp_fault_o;
  logic        f_im_burst_attrs_ok_o, f_dm_burst_attrs_ok_o, f_wr_burst_attrs_ok_o;
  logic        f_dm_cache_match_o, f_wr_cache_match_o;

  // Use a finite CACHEABLE_END to also prove P3-HYG-01 bounded range equivalence.
  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W        (64),
      .DATA_W        (64),
      .ID_W          (4),
      .REQ_ID_W      (2),
      .EPOCH_W       (7),
      .CACHEABLE_BASE(64'h0000_0000_8000_0000),
      .CACHEABLE_END (64'h0000_0000_8FFF_FFFF),
      .BURST_64B_EN  (1'b1)
  ) dut (
      .clk_i             (clk_i),
      .rst_i             (rst_i),
      .imem_req_valid_i  (imem_req_valid_i),
      .imem_req_ready_o  (imem_req_ready_o),
      .imem_req_addr_i   (imem_req_addr_i),
      .imem_req_size_i   (imem_req_size_i),
      .imem_req_id_i     (imem_req_id_i),
      .imem_req_epoch_i  (imem_req_epoch_i),
      .imem_rsp_valid_o  (imem_rsp_valid_o),
      .imem_rsp_ready_i  (imem_rsp_ready_i),
      .imem_rsp_rdata_o  (imem_rsp_rdata_o),
      .imem_rsp_fault_o  (imem_rsp_fault_o),
      .imem_rsp_id_o     (imem_rsp_id_o),
      .imem_rsp_epoch_o  (imem_rsp_epoch_o),
      .imem_rsp_len_o    (imem_rsp_len_o),
      .dmem_req_valid_i  (dmem_req_valid_i),
      .dmem_req_ready_o  (dmem_req_ready_o),
      .dmem_req_we_i     (dmem_req_we_i),
      .dmem_req_addr_i   (dmem_req_addr_i),
      .dmem_req_size_i   (dmem_req_size_i),
      .dmem_req_wstrb_i  (dmem_req_wstrb_i),
      .dmem_req_wdata_i  (dmem_req_wdata_i),
      .dmem_req_amo_i    (dmem_req_amo_i),
      .dmem_req_amo_op_i (dmem_req_amo_op_i),
      .dmem_req_aq_i     (dmem_req_aq_i),
      .dmem_req_rl_i     (dmem_req_rl_i),
      .dmem_req_pbmt_i   (dmem_req_pbmt_i),
      .dmem_rsp_valid_o  (dmem_rsp_valid_o),
      .dmem_rsp_ready_i  (dmem_rsp_ready_i),
      .dmem_rsp_rdata_o  (dmem_rsp_rdata_o),
      .dmem_rsp_fault_o  (dmem_rsp_fault_o),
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
      .snoop_inv_valid_i (1'b0),
      .snoop_inv_all_i   (1'b0),
      .snoop_inv_pa_i    (64'd0),
      .f_im_state_o          (f_im_state_o),
      .f_dm_rd_state_o       (f_dm_rd_state_o),
      .f_wr_state_o          (f_wr_state_o),
      .f_ar_valid_o          (f_ar_valid_o),
      .f_ar_is_imem_o        (f_ar_is_imem_o),
      .f_im_ar_pending_o     (f_im_ar_pending_o),
      .f_dm_ar_pending_o     (f_dm_ar_pending_o),
      .f_im_ar_burst_o       (f_im_ar_burst_o),
      .f_dm_ar_burst_o       (f_dm_ar_burst_o),
      .f_im_axi_rd_busy_o    (f_im_axi_rd_busy_o),
      .f_dm_axi_rd_busy_o    (f_dm_axi_rd_busy_o),
      .f_im_axi_burst_o      (f_im_axi_burst_o),
      .f_dm_axi_burst_o      (f_dm_axi_burst_o),
      .f_im_axi_beat_o       (f_im_axi_beat_o),
      .f_dm_axi_beat_o       (f_dm_axi_beat_o),
      .f_im_lbuf_valid_o     (f_im_lbuf_valid_o),
      .f_dm_lbuf_valid_o     (f_dm_lbuf_valid_o),
      .f_im_lbuf_beat_v_o    (f_im_lbuf_beat_v_o),
      .f_dm_lbuf_beat_v_o    (f_dm_lbuf_beat_v_o),
      .f_aw_pending_o        (f_aw_pending_o),
      .f_w_pending_o         (f_w_pending_o),
      .f_wr_len_o            (f_wr_len_o),
      .f_w_beat_o            (f_w_beat_o),
      .f_wr_cnt_o            (f_wr_cnt_o),
      .f_wr_rsp_rem_o        (f_wr_rsp_rem_o),
      .f_im_split_o          (f_im_split_o),
      .f_im_beat2_o          (f_im_beat2_o),
      .f_im_addr_low_o       (f_im_addr_low_o),
      .f_im_size_o           (f_im_size_o),
      .f_im_rsp_lo16_o       (f_im_rsp_lo16_o),
      .f_im_id_o             (f_im_id_o),
      .f_im_epoch_o          (f_im_epoch_o),
      .f_im_rsp_fault_o      (f_im_rsp_fault_o),
      .f_dm_rsp_fault_o      (f_dm_rsp_fault_o),
      .f_wr_rsp_fault_o      (f_wr_rsp_fault_o),
      .f_im_burst_attrs_ok_o (f_im_burst_attrs_ok_o),
      .f_dm_burst_attrs_ok_o (f_dm_burst_attrs_ok_o),
      .f_wr_burst_attrs_ok_o (f_wr_burst_attrs_ok_o),
      .f_dm_cache_match_o    (f_dm_cache_match_o),
      .f_wr_cache_match_o    (f_wr_cache_match_o)
  );

  logic f_past_valid;
  logic f_wr_amo_q;
  logic f_wr_b_exok_q;
  logic f_wr_b_exfail_q;
  logic f_wr_b_fault_q;

  initial begin
    f_past_valid    = 1'b0;
    f_wr_amo_q      = 1'b0;
    f_wr_b_exok_q   = 1'b0;
    f_wr_b_exfail_q = 1'b0;
    f_wr_b_fault_q  = 1'b0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
    if (rst_i) begin
      f_wr_amo_q      <= 1'b0;
      f_wr_b_exok_q   <= 1'b0;
      f_wr_b_exfail_q <= 1'b0;
      f_wr_b_fault_q  <= 1'b0;
    end else begin
      if ((f_wr_state_o == 3'd0) && dmem_req_valid_i && dmem_req_ready_o && dmem_req_we_i) begin
        f_wr_amo_q <= dmem_req_amo_i;
      end
      if (m_axi_bvalid_i && m_axi_bready_o) begin
        f_wr_b_fault_q  <= m_axi_bresp_i[1] || (m_axi_bid_i != 4'd1);
        f_wr_b_exok_q   <= f_wr_amo_q && !m_axi_bresp_i[1] && (m_axi_bid_i == 4'd1) && (m_axi_bresp_i == 2'b01);
        f_wr_b_exfail_q <= f_wr_amo_q && !m_axi_bresp_i[1] && (m_axi_bid_i == 4'd1) && (m_axi_bresp_i == 2'b00);
      end
      if ((f_wr_state_o == 3'd4) && dmem_rsp_ready_i && (f_wr_rsp_rem_o <= 4'd1)) begin
        f_wr_b_exok_q   <= 1'b0;
        f_wr_b_exfail_q <= 1'b0;
      end
    end

    if (!rst_i) begin
      assert(f_wr_state_o <= 3'd4);
      assert(!((f_dm_rd_state_o != 2'd0) && (f_wr_state_o != 3'd0)));
      assert(!((f_wr_state_o != 3'd0) &&
               (f_dm_axi_rd_busy_o || f_dm_ar_pending_o || (f_ar_valid_o && !f_ar_is_imem_o))));
      assert(!(f_dm_ar_pending_o && (f_ar_valid_o && !f_ar_is_imem_o)));
      assert(!(f_dm_ar_pending_o && f_dm_axi_rd_busy_o));
      assert(!((f_ar_valid_o && !f_ar_is_imem_o) && f_dm_axi_rd_busy_o));
      if (f_dm_rd_state_o == 2'd1) begin
        assert(f_dm_ar_pending_o || (f_ar_valid_o && !f_ar_is_imem_o) || f_dm_axi_rd_busy_o);
        if (f_dm_axi_rd_busy_o && f_dm_axi_burst_o) assert(f_dm_axi_beat_o == 3'd0);
      end else begin
        assert(!f_dm_ar_pending_o && !(f_ar_valid_o && !f_ar_is_imem_o));
        if (f_dm_axi_rd_busy_o) assert(f_dm_axi_burst_o);
      end
      if (f_wr_state_o != 3'd0) begin
        assert(f_wr_amo_q == m_axi_awlock_o);
        assert(f_wr_cache_match_o);
        if (f_wr_state_o == 3'd1) assert(!f_wr_amo_q && f_wr_cnt_o >= 4'd1 && f_wr_cnt_o <= 4'd7 && f_wr_rsp_rem_o == f_wr_cnt_o && !f_aw_pending_o && !f_w_pending_o);
        if (f_wr_state_o == 3'd2) assert((f_aw_pending_o || f_w_pending_o) && (f_w_beat_o <= f_wr_len_o) && (f_wr_rsp_rem_o == ({1'b0, f_wr_len_o} + 4'd1)));
        if (f_wr_state_o == 3'd2 && f_wr_amo_q) assert(f_wr_len_o == 3'd0);
        if (f_wr_state_o == 3'd3) assert(!f_aw_pending_o && !f_w_pending_o && (f_wr_rsp_rem_o == ({1'b0, f_wr_len_o} + 4'd1)));
        if (f_wr_state_o == 3'd4) assert(!f_aw_pending_o && !f_w_pending_o && f_wr_rsp_rem_o >= 4'd1 && f_wr_rsp_rem_o <= 4'd8);
      end else begin
        assert(!f_aw_pending_o && !f_w_pending_o && (f_wr_rsp_rem_o == 4'd0));
      end
      if (f_dm_ar_pending_o) assert(f_dm_cache_match_o);
      if (m_axi_awvalid_o) begin
        assert(m_axi_awlock_o == f_wr_amo_q);
        if (m_axi_awlock_o) assert(m_axi_awlen_o == 8'd0);
      end
      if (f_wr_state_o == 3'd4) begin
        assert(dmem_rsp_valid_o);
        assert(f_wr_rsp_fault_o == f_wr_b_fault_q);
        assert(!(f_wr_b_exok_q && f_wr_b_exfail_q));
        assert(!(f_wr_b_exok_q && f_wr_b_fault_q));
        assert(!(f_wr_b_exfail_q && f_wr_b_fault_q));
        // Exclusive win (EXOKAY): status 0, no bus error.
        if (f_wr_b_exok_q)
          excl_win_exokay: assert(!dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd0));
        // Exclusive contention fail (OKAY): status 1, distinct from bus error!
        if (f_wr_b_exfail_q)
          excl_fail_okay: assert(!dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd1));
        // Bus error (SLVERR/DECERR/bad BID): fault=1, status 0.
        if (f_wr_b_fault_q)
          excl_bus_err: assert(dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd0));
        // Non-exclusive OKAY: status 0, no fault.
        if (!f_wr_amo_q && !f_wr_b_fault_q)
          normal_okay: assert(!dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd0));
      end
    end

`ifdef FORMAL_COVER
    if (!rst_i) begin
      cover((f_wr_state_o == 3'd4) && f_wr_b_exok_q   && !dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd0));
      cover((f_wr_state_o == 3'd4) && f_wr_b_exfail_q && !dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd1));
      cover((f_wr_state_o == 3'd4) && f_wr_amo_q && f_wr_b_fault_q && dmem_rsp_fault_o);
      cover((f_wr_state_o == 3'd4) && !f_wr_amo_q && !f_wr_b_fault_q && !dmem_rsp_fault_o && (dmem_rsp_rdata_o == 64'd0));
      cover(m_axi_awvalid_o && (m_axi_awaddr_o > 64'h0000_0000_8FFF_FFFF) && !m_axi_awlock_o && (m_axi_awcache_o == 4'b0000));
    end
`endif
  end
endmodule : w26_cluster_axi4_excl

`default_nettype wire
