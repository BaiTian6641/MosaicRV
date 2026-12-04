// ============================================================================
// axi4_bridge_harness.sv -- Formal verification harness for the Wave 21
// 8-beat 64B burst + multi-outstanding `w4_chimera_mpu_axi4_bridge`
// (BMC + k-induction prove + cover + negative-control mutant
// `W4_AXI4_MUTANT_DROP_VALID_HOLD`).
// ============================================================================

`default_nettype none

module axi4_bridge_harness (
    input  logic        clk_i,
    input  logic        rst_i,

    input  logic        imem_req_valid_i,
    input  logic [63:0] imem_req_addr_i,
    input  logic [2:0]  imem_req_size_i,
    input  logic [1:0]  imem_req_id_i,
    input  logic [6:0]  imem_req_epoch_i,
    input  logic        imem_rsp_ready_i,

    input  logic        dmem_req_valid_i,
    input  logic        dmem_req_we_i,
    input  logic [63:0] dmem_req_addr_i,
    input  logic [2:0]  dmem_req_size_i,
    input  logic [7:0]  dmem_req_wstrb_i,
    input  logic [63:0] dmem_req_wdata_i,
    input  logic        dmem_req_amo_i,
    input  logic [3:0]  dmem_req_amo_op_i,
    input  logic        dmem_req_aq_i,
    input  logic        dmem_req_rl_i,
    input  logic        dmem_rsp_ready_i,

    input  logic        m_axi_awready_i,
    input  logic        m_axi_wready_i,
    input  logic [3:0]  m_axi_bid_i,
    input  logic [1:0]  m_axi_bresp_i,
    input  logic        m_axi_bvalid_i,
    input  logic        m_axi_arready_i,
    input  logic [3:0]  m_axi_rid_i,
    input  logic [63:0] m_axi_rdata_i,
    input  logic [1:0]  m_axi_rresp_i,
    input  logic        m_axi_rlast_i,
    input  logic        m_axi_rvalid_i
);

  logic        imem_req_ready_o;
  logic        imem_rsp_valid_o;
  logic [63:0] imem_rsp_rdata_o;
  logic        imem_rsp_fault_o;
  logic [1:0]  imem_rsp_id_o;
  logic [6:0]  imem_rsp_epoch_o;
  logic [2:0]  imem_rsp_len_o;

  logic        dmem_req_ready_o;
  logic        dmem_rsp_valid_o;
  logic [63:0] dmem_rsp_rdata_o;
  logic        dmem_rsp_fault_o;

  logic [3:0]  m_axi_awid_o;
  logic [63:0] m_axi_awaddr_o;
  logic [7:0]  m_axi_awlen_o;
  logic [2:0]  m_axi_awsize_o;
  logic [1:0]  m_axi_awburst_o;
  logic        m_axi_awlock_o;
  logic [3:0]  m_axi_awcache_o;
  logic [2:0]  m_axi_awprot_o;
  logic [3:0]  m_axi_awqos_o;
  logic        m_axi_awvalid_o;

  logic [63:0] m_axi_wdata_o;
  logic [7:0]  m_axi_wstrb_o;
  logic        m_axi_wlast_o;
  logic        m_axi_wvalid_o;
  logic        m_axi_bready_o;

  logic [3:0]  m_axi_arid_o;
  logic [63:0] m_axi_araddr_o;
  logic [7:0]  m_axi_arlen_o;
  logic [2:0]  m_axi_arsize_o;
  logic [1:0]  m_axi_arburst_o;
  logic        m_axi_arlock_o;
  logic [3:0]  m_axi_arcache_o;
  logic [2:0]  m_axi_arprot_o;
  logic [3:0]  m_axi_arqos_o;
  logic        m_axi_arvalid_o;
  logic        m_axi_rready_o;

  logic [1:0]  f_im_state_o;
  logic [1:0]  f_dm_rd_state_o;
  logic [2:0]  f_wr_state_o;
  logic        f_ar_valid_o;
  logic        f_ar_is_imem_o;
  logic        f_im_ar_pending_o;
  logic        f_dm_ar_pending_o;
  logic        f_im_ar_burst_o;
  logic        f_dm_ar_burst_o;
  logic        f_im_axi_rd_busy_o;
  logic        f_dm_axi_rd_busy_o;
  logic        f_im_axi_burst_o;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        f_dm_axi_burst_o;
  logic [2:0]  f_im_axi_beat_o;
  logic [2:0]  f_dm_axi_beat_o;
  logic        f_im_lbuf_valid_o;
  logic        f_dm_lbuf_valid_o;
  logic [7:0]  f_im_lbuf_beat_v_o;
  logic [7:0]  f_dm_lbuf_beat_v_o;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        f_aw_pending_o;
  logic        f_w_pending_o;
  logic [2:0]  f_wr_len_o;
  logic [2:0]  f_w_beat_o;
  logic [3:0]  f_wr_cnt_o;
  logic [3:0]  f_wr_rsp_rem_o;
  logic        f_im_split_o;
  logic        f_im_beat2_o;
  logic [2:0]  f_im_addr_low_o;
  logic [2:0]  f_im_size_o;
  logic [15:0] f_im_rsp_lo16_o;
  logic [1:0]  f_im_id_o;
  logic [6:0]  f_im_epoch_o;
  logic        f_im_rsp_fault_o;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        f_dm_rsp_fault_o;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        f_wr_rsp_fault_o;
  logic        f_im_burst_attrs_ok_o;
  logic        f_dm_burst_attrs_ok_o;
  logic        f_wr_burst_attrs_ok_o;
  logic        f_dm_cache_match_o;
  logic        f_wr_cache_match_o;

  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W       (64),
      .DATA_W       (64),
      .ID_W         (4),
      .REQ_ID_W     (2),
      .EPOCH_W      (7),
      .BURST_64B_EN (1'b1)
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
      .m_axi_rready_o    (m_axi_rready_o)
`ifdef FORMAL
      ,
      .f_im_state_o       (f_im_state_o),
      .f_dm_rd_state_o    (f_dm_rd_state_o),
      .f_wr_state_o       (f_wr_state_o),
      .f_ar_valid_o       (f_ar_valid_o),
      .f_ar_is_imem_o     (f_ar_is_imem_o),
      .f_im_ar_pending_o  (f_im_ar_pending_o),
      .f_dm_ar_pending_o  (f_dm_ar_pending_o),
      .f_im_ar_burst_o    (f_im_ar_burst_o),
      .f_dm_ar_burst_o    (f_dm_ar_burst_o),
      .f_im_axi_rd_busy_o (f_im_axi_rd_busy_o),
      .f_dm_axi_rd_busy_o (f_dm_axi_rd_busy_o),
      .f_im_axi_burst_o   (f_im_axi_burst_o),
      .f_dm_axi_burst_o   (f_dm_axi_burst_o),
      .f_im_axi_beat_o    (f_im_axi_beat_o),
      .f_dm_axi_beat_o    (f_dm_axi_beat_o),
      .f_im_lbuf_valid_o  (f_im_lbuf_valid_o),
      .f_dm_lbuf_valid_o  (f_dm_lbuf_valid_o),
      .f_im_lbuf_beat_v_o (f_im_lbuf_beat_v_o),
      .f_dm_lbuf_beat_v_o (f_dm_lbuf_beat_v_o),
      .f_aw_pending_o     (f_aw_pending_o),
      .f_w_pending_o      (f_w_pending_o),
      .f_wr_len_o         (f_wr_len_o),
      .f_w_beat_o         (f_w_beat_o),
      .f_wr_cnt_o         (f_wr_cnt_o),
      .f_wr_rsp_rem_o     (f_wr_rsp_rem_o),
      .f_im_split_o       (f_im_split_o),
      .f_im_beat2_o       (f_im_beat2_o),
      .f_im_addr_low_o    (f_im_addr_low_o),
      .f_im_size_o        (f_im_size_o),
      .f_im_rsp_lo16_o    (f_im_rsp_lo16_o),
      .f_im_id_o          (f_im_id_o),
      .f_im_epoch_o       (f_im_epoch_o),
      .f_im_rsp_fault_o   (f_im_rsp_fault_o),
      .f_dm_rsp_fault_o   (f_dm_rsp_fault_o),
      .f_wr_rsp_fault_o   (f_wr_rsp_fault_o),
      .f_im_burst_attrs_ok_o (f_im_burst_attrs_ok_o),
      .f_dm_burst_attrs_ok_o (f_dm_burst_attrs_ok_o),
      .f_wr_burst_attrs_ok_o (f_wr_burst_attrs_ok_o),
      .f_dm_cache_match_o    (f_dm_cache_match_o),
      .f_wr_cache_match_o    (f_wr_cache_match_o)
`endif
  );

`ifdef FORMAL
  logic        f_past_valid;
  logic        f_im_inflight_q;
  logic [1:0]  f_im_id_q;
  logic [6:0]  f_im_epoch_q;
  logic        f_split_off6_q;
  logic [15:0] f_beat0_hi16_q;
  logic [15:0] f_beat1_lo16_q;
  logic        f_wr_fault_q;
  logic        f_aw_sent_q;
  logic [3:0]  f_w_beats_sent_q;
  logic [2:0]  f_aw_len_cap_q;

  initial begin
    f_past_valid     = 1'b0;
    f_im_inflight_q  = 1'b0;
    f_im_id_q        = 2'd0;
    f_im_epoch_q     = 7'd0;
    f_split_off6_q   = 1'b0;
    f_beat0_hi16_q   = 16'd0;
    f_beat1_lo16_q   = 16'd0;
    f_wr_fault_q     = 1'b0;
    f_aw_sent_q      = 1'b0;
    f_w_beats_sent_q = 4'd0;
    f_aw_len_cap_q   = 3'd0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (rst_i) begin
      f_im_inflight_q  <= 1'b0;
      f_im_id_q        <= 2'd0;
      f_im_epoch_q     <= 7'd0;
      f_split_off6_q   <= 1'b0;
      f_beat0_hi16_q   <= 16'd0;
      f_beat1_lo16_q   <= 16'd0;
      f_wr_fault_q     <= 1'b0;
      f_aw_sent_q      <= 1'b0;
      f_w_beats_sent_q <= 4'd0;
      f_aw_len_cap_q   <= 3'd0;
    end else begin
      // IMEM shadow tracker
      if (imem_req_valid_i && imem_req_ready_o) begin
        f_im_inflight_q <= 1'b1;
        f_im_id_q       <= imem_req_id_i;
        f_im_epoch_q    <= imem_req_epoch_i;
        f_split_off6_q  <= (imem_req_size_i == 3'd2) && (imem_req_addr_i[2:0] == 3'd6);
      end else if (imem_rsp_valid_o && imem_rsp_ready_i) begin
        f_im_inflight_q <= 1'b0;
        f_split_off6_q  <= 1'b0;
      end

      // Track PC%8==6 split read beats (single-beat non-burst IMEM reads)
      if (m_axi_rvalid_i && m_axi_rready_o && m_axi_rlast_i &&
          f_im_axi_rd_busy_o && !f_im_axi_burst_o &&
          (!f_dm_axi_rd_busy_o || (m_axi_rid_i == 4'd0))) begin
        if (f_split_off6_q && !f_im_beat2_o) begin
          f_beat0_hi16_q <= m_axi_rdata_i[63:48];
        end else if (f_split_off6_q && f_im_beat2_o) begin
          f_beat1_lo16_q <= m_axi_rdata_i[15:0];
        end
      end

      // Track AW + W beat count conservation across every write burst
      if (m_axi_awvalid_o && m_axi_awready_i) begin
        f_aw_sent_q    <= 1'b1;
        f_aw_len_cap_q <= m_axi_awlen_o[2:0];
      end
      if (m_axi_wvalid_o && m_axi_wready_i) begin
        f_w_beats_sent_q <= f_w_beats_sent_q + 4'd1;
      end
      if (m_axi_bvalid_i && m_axi_bready_o) begin
        f_wr_fault_q     <= m_axi_bresp_i[1] || (m_axi_bid_i != 4'd1);
        f_aw_sent_q      <= 1'b0;
        f_w_beats_sent_q <= 4'd0;
      end
    end

    // --------------------------------------------------- Inductive Invariants
    if (!rst_i) begin
      // Valid FSM state encodings
      assert(f_wr_state_o <= 3'd4);
      assert(f_im_inflight_q == (f_im_state_o != 2'd0));

      // DMEM Read vs Write strict mutual exclusion & IMEM write-accept interlock
      assert(!(imem_req_ready_o && dmem_req_valid_i && dmem_req_ready_o && dmem_req_we_i));
      assert(!((f_dm_rd_state_o != 2'd0) && (f_wr_state_o != 3'd0)));
      assert(!((f_wr_state_o != 3'd0) &&
               (f_dm_axi_rd_busy_o || f_dm_ar_pending_o || (f_ar_valid_o && !f_ar_is_imem_o))));

      // Per-ID AR/R pipeline one-hot exclusion (at most 1 AXI4 read per ID)
      assert(!(f_im_ar_pending_o && (f_ar_valid_o && f_ar_is_imem_o)));
      assert(!(f_im_ar_pending_o && f_im_axi_rd_busy_o));
      assert(!((f_ar_valid_o && f_ar_is_imem_o) && f_im_axi_rd_busy_o));
      assert(!(f_dm_ar_pending_o && (f_ar_valid_o && !f_ar_is_imem_o)));
      assert(!(f_dm_ar_pending_o && f_dm_axi_rd_busy_o));
      assert(!((f_ar_valid_o && !f_ar_is_imem_o) && f_dm_axi_rd_busy_o));

      // Burst attribute inductive invariants
      if (f_im_ar_pending_o && f_im_ar_burst_o) assert(f_im_burst_attrs_ok_o);
      if (f_dm_ar_pending_o)                    assert(f_dm_cache_match_o);
      if (f_dm_ar_pending_o && f_dm_ar_burst_o) assert(f_dm_burst_attrs_ok_o);
      if (f_wr_state_o != 3'd0)                 assert(f_wr_cache_match_o);
      if ((f_wr_state_o == 3'd1) || ((f_wr_state_o != 3'd0) && (f_wr_len_o != 3'd0))) begin
        assert(f_wr_burst_attrs_ok_o);
      end
      if (f_im_state_o == 2'd1) begin
        assert(f_im_ar_pending_o || (f_ar_valid_o && f_ar_is_imem_o) || f_im_axi_rd_busy_o);
        if (f_im_axi_rd_busy_o && f_im_axi_burst_o) assert(f_im_axi_beat_o == 3'd0);
      end else begin
        assert(!f_im_ar_pending_o && !(f_ar_valid_o && f_ar_is_imem_o));
        if (f_im_axi_rd_busy_o) assert(f_im_axi_burst_o);
      end
      if (f_dm_rd_state_o == 2'd1) begin
        assert(f_dm_ar_pending_o || (f_ar_valid_o && !f_ar_is_imem_o) || f_dm_axi_rd_busy_o);
        if (f_dm_axi_rd_busy_o && f_dm_axi_burst_o) assert(f_dm_axi_beat_o == 3'd0);
      end else begin
        assert(!f_dm_ar_pending_o && !(f_ar_valid_o && !f_ar_is_imem_o));
        if (f_dm_axi_rd_busy_o) assert(f_dm_axi_burst_o);
      end

      // Split PC%8==6 invariants
      if (f_im_state_o == 2'd0 || f_im_state_o == 2'd2 || f_im_state_o == 2'd3) begin
        assert(!f_im_split_o && !f_im_beat2_o);
      end
      if (f_im_state_o == 2'd0) begin
        assert(!f_split_off6_q);
      end
      if (f_im_beat2_o) begin
        assert(f_im_split_o);
      end
      if (f_im_split_o) begin
        if (f_im_ar_pending_o)              assert(!f_im_ar_burst_o);
        if (f_ar_valid_o && f_ar_is_imem_o) assert(m_axi_arlen_o == 8'd0);
        if (f_im_axi_rd_busy_o)             assert(!f_im_axi_burst_o);
      end
      if (f_split_off6_q) begin
        assert(f_im_inflight_q);
        assert(f_im_state_o != 2'd2);
        assert(f_im_addr_low_o == 3'd6);
        assert(f_im_size_o == 3'd2);
        if (f_im_state_o == 2'd1) begin
          assert(f_im_split_o);
          if (f_im_beat2_o) begin
            assert(f_im_rsp_lo16_o == f_beat0_hi16_q);
          end
        end
        if (f_im_state_o == 2'd3 && !f_im_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end

      // IMEM ID/epoch conservation
      if (f_im_state_o != 2'd0) begin
        assert(f_im_id_o == f_im_id_q);
        assert(f_im_epoch_o == f_im_epoch_q);
      end

      // Write engine AW/W/B invariants
      if (f_wr_state_o == 3'd1) begin
        assert(f_wr_cnt_o >= 4'd1 && f_wr_cnt_o <= 4'd7);
        assert(f_wr_rsp_rem_o == f_wr_cnt_o);
        assert(!f_aw_pending_o && !f_w_pending_o);
        assert(!f_aw_sent_q && (f_w_beats_sent_q == 4'd0));
      end else if (f_wr_state_o == 3'd2) begin
        assert(f_aw_pending_o || f_w_pending_o);
        assert(f_w_beat_o <= f_wr_len_o);
        assert(f_wr_rsp_rem_o == ({1'b0, f_wr_len_o} + 4'd1));
        assert(f_aw_sent_q == !f_aw_pending_o);
        if (f_aw_sent_q) assert(f_aw_len_cap_q == f_wr_len_o);
        if (f_w_pending_o) begin
          assert(f_w_beats_sent_q == {1'b0, f_w_beat_o});
        end else begin
          assert(f_w_beats_sent_q == ({1'b0, f_wr_len_o} + 4'd1));
        end
      end else if (f_wr_state_o == 3'd3) begin
        assert(!f_aw_pending_o && !f_w_pending_o);
        assert(f_aw_sent_q);
        assert(f_aw_len_cap_q == f_wr_len_o);
        assert(f_w_beats_sent_q == ({1'b0, f_wr_len_o} + 4'd1));
        assert(f_wr_rsp_rem_o == ({1'b0, f_wr_len_o} + 4'd1));
      end else if (f_wr_state_o == 3'd4) begin
        assert(!f_aw_pending_o && !f_w_pending_o);
        assert(!f_aw_sent_q && (f_w_beats_sent_q == 4'd0));
        assert(f_wr_rsp_rem_o >= 4'd1 && f_wr_rsp_rem_o <= 4'd8);
        assert(f_wr_rsp_fault_o == f_wr_fault_q);
      end else begin
        assert(!f_aw_pending_o && !f_w_pending_o);
        assert(!f_aw_sent_q && (f_w_beats_sent_q == 4'd0));
        assert(f_wr_rsp_rem_o == 4'd0);
      end
    end

    // ---------------- P1..P3: AXI4 VALID & payload stability while !READY
    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      if ($past(m_axi_awvalid_o && !m_axi_awready_i)) begin
        assert(m_axi_awvalid_o);
        assert($stable(m_axi_awid_o));
        assert($stable(m_axi_awaddr_o));
        assert($stable(m_axi_awlen_o));
        assert($stable(m_axi_awsize_o));
        assert($stable(m_axi_awburst_o));
        assert($stable(m_axi_awlock_o));
        assert($stable(m_axi_awcache_o));
        assert($stable(m_axi_awprot_o));
        assert($stable(m_axi_awqos_o));
      end

      if ($past(m_axi_wvalid_o && !m_axi_wready_i)) begin
        assert(m_axi_wvalid_o);
        assert($stable(m_axi_wdata_o));
        assert($stable(m_axi_wstrb_o));
        assert($stable(m_axi_wlast_o));
      end

      // Directly catches W4_AXI4_MUTANT_DROP_VALID_HOLD!
      if ($past(m_axi_arvalid_o && !m_axi_arready_i)) begin
        assert(m_axi_arvalid_o);
        assert($stable(m_axi_arid_o));
        assert($stable(m_axi_araddr_o));
        assert($stable(m_axi_arlen_o));
        assert($stable(m_axi_arsize_o));
        assert($stable(m_axi_arburst_o));
        assert($stable(m_axi_arlock_o));
        assert($stable(m_axi_arcache_o));
        assert($stable(m_axi_arprot_o));
        assert($stable(m_axi_arqos_o));
      end

      // Native response stability until core ready
      if ($past(imem_rsp_valid_o && !imem_rsp_ready_i)) begin
        assert(imem_rsp_valid_o);
        assert($stable(imem_rsp_rdata_o));
        assert($stable(imem_rsp_fault_o));
        assert($stable(imem_rsp_id_o));
        assert($stable(imem_rsp_epoch_o));
        assert($stable(imem_rsp_len_o));
      end
      if ($past(dmem_rsp_valid_o && !dmem_rsp_ready_i)) begin
        assert(dmem_rsp_valid_o);
        assert($stable(dmem_rsp_rdata_o));
        assert($stable(dmem_rsp_fault_o));
      end
    end

    // ---------------- P4: Burst legality, 4 KiB rule & AMBA AxCACHE/AxPROT
    if (!rst_i) begin
      if (m_axi_arvalid_o) begin
        assert((m_axi_arlen_o == 8'd0) || (m_axi_arlen_o == 8'd7));
        assert(m_axi_arburst_o == 2'b01);
        assert(m_axi_arsize_o <= 3'd3);
        assert(m_axi_arid_o == (f_ar_is_imem_o ? 4'd0 : 4'd1));
        assert(m_axi_arprot_o[2] == f_ar_is_imem_o);
        if (m_axi_arlen_o != 8'd0) begin
          // 8-beat burst strictly 64B aligned, cacheable, size=8B, non-exclusive
          assert(m_axi_araddr_o[5:0] == 6'd0);
          assert(m_axi_arsize_o == 3'd3);
          assert(!m_axi_arlock_o);
          assert(m_axi_arcache_o == 4'b1111);
        end
        if (m_axi_arlock_o) begin
          assert(m_axi_arlen_o == 8'd0);
          assert(m_axi_arcache_o == 4'b0010);
        end
        if (m_axi_araddr_o < 64'h8000_0000) begin
          assert(m_axi_arlen_o == 8'd0);
          if (!m_axi_arlock_o) begin
            assert(m_axi_arcache_o == (f_ar_is_imem_o ? 4'b0010 : 4'b0000));
          end
        end
      end

      if (m_axi_awvalid_o) begin
        assert(m_axi_awlen_o <= 8'd7);
        assert(m_axi_awburst_o == 2'b01);
        assert(m_axi_awsize_o <= 3'd3);
        assert(m_axi_awid_o == 4'd1);
        assert(m_axi_awprot_o[2] == 1'b0);
        if (m_axi_awlen_o != 8'd0) begin
          // Multi-beat write burst strictly 64B aligned, cacheable, size=8B, non-exclusive
          assert(m_axi_awaddr_o[5:0] == 6'd0);
          assert(m_axi_awsize_o == 3'd3);
          assert(!m_axi_awlock_o);
          assert(m_axi_awcache_o == 4'b1111);
        end
        if (m_axi_awlock_o) begin
          assert(m_axi_awlen_o == 8'd0);
          assert(m_axi_awcache_o == 4'b0010);
        end
        if (m_axi_awaddr_o < 64'h8000_0000) begin
          assert(m_axi_awlen_o == 8'd0);
          if (!m_axi_awlock_o) begin
            assert(m_axi_awcache_o == 4'b0000);
          end
        end
      end

      if (m_axi_wvalid_o) begin
        assert(m_axi_wlast_o == (f_w_beat_o == f_wr_len_o));
        if (f_wr_len_o != 3'd0) begin
          assert(m_axi_wstrb_o == 8'hFF);
        end
      end

      // P5: Response identity & fault conservation
      if (imem_rsp_valid_o) begin
        assert(f_im_inflight_q);
        assert(imem_rsp_id_o == f_im_id_q);
        assert(imem_rsp_epoch_o == f_im_epoch_q);
        if (f_split_off6_q && !imem_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      if (dmem_rsp_valid_o && (f_wr_state_o == 3'd4)) begin
        assert(dmem_rsp_fault_o == f_wr_fault_q);
      end
    end

`ifdef FORMAL_COVER
    // Cover 8-beat bursts, multi-outstanding concurrency, MMIO, AMO, and PC%8==6 split
    cover(!rst_i && m_axi_arvalid_o && (m_axi_arlen_o == 8'd7) && !f_ar_is_imem_o); // 8-beat DMEM read burst
    cover(!rst_i && m_axi_arvalid_o && (m_axi_arlen_o == 8'd7) &&  f_ar_is_imem_o); // 8-beat IMEM read burst
    cover(!rst_i && m_axi_awvalid_o && (m_axi_awlen_o == 8'd7));                    // 8-beat DMEM write burst
    cover(!rst_i && f_im_axi_rd_busy_o && f_dm_axi_rd_busy_o);                      // Concurrent IMEM + DMEM reads
    cover(!rst_i && f_im_axi_rd_busy_o && (f_wr_state_o == 3'd2));                  // Concurrent IMEM read + DMEM write
    cover(!rst_i && m_axi_awvalid_o && !m_axi_wvalid_o);                            // W finished before AW
    cover(!rst_i && !m_axi_awvalid_o && m_axi_wvalid_o);                            // AW accepted before W
    cover(!rst_i && m_axi_arvalid_o && m_axi_arlock_o);                             // Exclusive AMO read
    cover(!rst_i && m_axi_awvalid_o && (m_axi_awcache_o == 4'b0000));               // Single-beat MMIO write
    cover(!rst_i && imem_rsp_valid_o && f_split_off6_q && !imem_rsp_fault_o &&
          (imem_rsp_rdata_o[31:16] != 16'd0));
`endif
  end
`endif

endmodule : axi4_bridge_harness

`default_nettype wire
