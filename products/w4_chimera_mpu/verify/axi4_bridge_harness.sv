// ============================================================================
// axi4_bridge_harness.sv -- Formal verification harness for
// `w4_chimera_mpu_axi4_bridge` (BMC + k-induction prove + cover + negative-
// control mutant `W4_AXI4_MUTANT_DROP_VALID_HOLD`).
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

  logic [2:0]  f_state_o;
  logic        f_aw_pending_o;
  logic        f_w_pending_o;
  logic        f_req_is_imem_o;
  logic        f_req_split_o;
  logic        f_req_beat2_o;
  logic [2:0]  f_req_addr_low_o;
  logic [2:0]  f_req_size_o;
  logic [15:0] f_rsp_lo16_o;
  logic [1:0]  f_req_id_o;
  logic [6:0]  f_req_epoch_o;
  logic        f_rsp_fault_o;

  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W   (64),
      .DATA_W   (64),
      .ID_W     (4),
      .REQ_ID_W (2),
      .EPOCH_W  (7)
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
      .f_state_o         (f_state_o),
      .f_aw_pending_o    (f_aw_pending_o),
      .f_w_pending_o     (f_w_pending_o),
      .f_req_is_imem_o   (f_req_is_imem_o),
      .f_req_split_o     (f_req_split_o),
      .f_req_beat2_o     (f_req_beat2_o),
      .f_req_addr_low_o  (f_req_addr_low_o),
      .f_req_size_o      (f_req_size_o),
      .f_rsp_lo16_o      (f_rsp_lo16_o),
      .f_req_id_o        (f_req_id_o),
      .f_req_epoch_o     (f_req_epoch_o),
      .f_rsp_fault_o     (f_rsp_fault_o)
`endif
  );

`ifdef FORMAL
  logic        f_past_valid;
  logic        f_inflight_q;
  logic        f_is_imem_q;
  logic        f_is_write_q;
  logic [1:0]  f_imem_id_q;
  logic [6:0]  f_imem_epoch_q;
  logic        f_expect_fault_q;
  logic        f_split_off6_q;
  logic [15:0] f_beat0_hi16_q;
  logic [15:0] f_beat1_lo16_q;

  initial begin
    f_past_valid     = 1'b0;
    f_inflight_q     = 1'b0;
    f_is_imem_q      = 1'b0;
    f_is_write_q     = 1'b0;
    f_imem_id_q      = 2'd0;
    f_imem_epoch_q   = 7'd0;
    f_expect_fault_q = 1'b0;
    f_split_off6_q   = 1'b0;
    f_beat0_hi16_q   = 16'd0;
    f_beat1_lo16_q   = 16'd0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (rst_i) begin
      f_inflight_q     <= 1'b0;
      f_is_imem_q      <= 1'b0;
      f_is_write_q     <= 1'b0;
      f_imem_id_q      <= 2'd0;
      f_imem_epoch_q   <= 7'd0;
      f_expect_fault_q <= 1'b0;
      f_split_off6_q   <= 1'b0;
      f_beat0_hi16_q   <= 16'd0;
      f_beat1_lo16_q   <= 16'd0;
    end else begin
      if (imem_req_valid_i && imem_req_ready_o) begin
        f_inflight_q   <= 1'b1;
        f_is_imem_q    <= 1'b1;
        f_is_write_q   <= 1'b0;
        f_imem_id_q    <= imem_req_id_i;
        f_imem_epoch_q <= imem_req_epoch_i;
        f_split_off6_q <= (imem_req_size_i == 3'd2) && (imem_req_addr_i[2:0] == 3'd6);
      end else if (dmem_req_valid_i && dmem_req_ready_o) begin
        f_inflight_q   <= 1'b1;
        f_is_imem_q    <= 1'b0;
        f_is_write_q   <= dmem_req_we_i;
        f_split_off6_q <= 1'b0;
      end else if ((imem_rsp_valid_o && imem_rsp_ready_i) ||
                   (dmem_rsp_valid_o && dmem_rsp_ready_i)) begin
        f_inflight_q   <= 1'b0;
        f_split_off6_q <= 1'b0;
      end

      if (m_axi_rvalid_i && m_axi_rready_o && m_axi_rlast_i) begin
        f_expect_fault_q <= m_axi_rresp_i[1] ||
                            (m_axi_rid_i != (f_is_imem_q ? 4'd0 : 4'd1));
        if (f_split_off6_q && !f_req_beat2_o) begin
          f_beat0_hi16_q <= m_axi_rdata_i[63:48];
        end else if (f_split_off6_q && f_req_beat2_o) begin
          f_beat1_lo16_q <= m_axi_rdata_i[15:0];
        end
      end else if (m_axi_bvalid_i && m_axi_bready_o) begin
        f_expect_fault_q <= m_axi_bresp_i[1] || (m_axi_bid_i != 4'd1);
      end
    end

    // Inductive invariants linking formal tracker and DUT FSM state
    if (!rst_i) begin
      assert(f_state_o <= 3'd5);
      assert(f_inflight_q == (f_state_o != 3'd0));
      if (f_state_o == 3'd0 || f_state_o == 3'd5 || !f_req_is_imem_o) begin
        assert(!f_req_split_o && !f_req_beat2_o);
      end
      if (f_state_o == 3'd0) begin
        assert(!f_split_off6_q);
      end
      if (f_req_beat2_o) begin
        assert(f_req_split_o && f_req_is_imem_o);
      end
      if (f_split_off6_q) begin
        assert(f_inflight_q && f_is_imem_q && f_req_is_imem_o);
        assert(f_req_addr_low_o == 3'd6);
        assert(f_req_size_o == 3'd2);
        if (f_state_o == 3'd1 || f_state_o == 3'd2) begin
          assert(f_req_split_o);
          if (f_req_beat2_o) begin
            assert(f_rsp_lo16_o == f_beat0_hi16_q);
          end
        end
        if (f_state_o == 3'd5 && !f_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      if (f_state_o == 3'd3) begin
        assert(f_aw_pending_o || f_w_pending_o);
        assert(!f_req_is_imem_o);
      end else begin
        assert(!f_aw_pending_o && !f_w_pending_o);
      end
      if (f_state_o != 3'd0) begin
        assert(f_is_imem_q == f_req_is_imem_o);
      end
      if (f_state_o == 3'd5) begin
        assert(f_rsp_fault_o == f_expect_fault_q);
      end
      if (f_state_o != 3'd0 && f_is_imem_q) begin
        assert(f_req_id_o == f_imem_id_q);
        assert(f_req_epoch_o == f_imem_epoch_q);
      end
      if (f_state_o == 3'd3 || f_state_o == 3'd4) begin
        assert(!f_is_imem_q && f_is_write_q);
      end
    end

    // P1..P3: AXI4 VALID and payload stability until READY handshake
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

      // Core response stability until core ready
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

    // P4: Channel legality & mutual exclusion
    if (!rst_i) begin
      assert(!(imem_req_ready_o && dmem_req_ready_o));
      assert(!(imem_rsp_valid_o && dmem_rsp_valid_o));
      assert(!(m_axi_arvalid_o && (m_axi_awvalid_o || m_axi_wvalid_o)));
      if (m_axi_arvalid_o) begin
        assert(m_axi_arlen_o == 8'd0);
        assert(m_axi_arburst_o == 2'b01);
        assert(m_axi_arsize_o <= 3'd3);
        assert(m_axi_arid_o == (f_is_imem_q ? 4'd0 : 4'd1));
        assert(m_axi_arprot_o[2] == f_is_imem_q);
      end
      if (m_axi_awvalid_o) begin
        assert(m_axi_awlen_o == 8'd0);
        assert(m_axi_awburst_o == 2'b01);
        assert(m_axi_awsize_o <= 3'd3);
        assert(m_axi_awid_o == 4'd1);
      end
      if (m_axi_wvalid_o) begin
        assert(m_axi_wlast_o == 1'b1);
      end
      // P5: Response routing, ID/epoch echo, fault propagation & PC%8==6 stitching
      if (imem_rsp_valid_o) begin
        assert(f_inflight_q && f_is_imem_q);
        assert(imem_rsp_id_o == f_imem_id_q);
        assert(imem_rsp_epoch_o == f_imem_epoch_q);
        assert(imem_rsp_fault_o == f_expect_fault_q);
        if (f_split_off6_q && !imem_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      if (dmem_rsp_valid_o) begin
        assert(f_inflight_q && !f_is_imem_q);
        assert(dmem_rsp_fault_o == f_expect_fault_q);
      end
    end

`ifdef FORMAL_COVER
    // Cover key real-world scenarios
    cover(!rst_i && imem_rsp_valid_o && imem_rsp_ready_i && !imem_rsp_fault_o);
    cover(!rst_i && dmem_rsp_valid_o && dmem_rsp_ready_i && f_is_write_q && !dmem_rsp_fault_o);
    cover(!rst_i && dmem_rsp_valid_o && dmem_rsp_ready_i && dmem_rsp_fault_o);
    cover(!rst_i && m_axi_awvalid_o && !m_axi_wvalid_o); // W accepted before AW
    cover(!rst_i && !m_axi_awvalid_o && m_axi_wvalid_o); // AW accepted before W
    cover(!rst_i && m_axi_arvalid_o && m_axi_arlock_o);  // Atomic exclusive read
    cover(!rst_i && imem_rsp_valid_o && f_split_off6_q && !imem_rsp_fault_o && (imem_rsp_rdata_o[31:16] != 16'd0));
`endif
  end
`endif

endmodule : axi4_bridge_harness

`default_nettype wire
