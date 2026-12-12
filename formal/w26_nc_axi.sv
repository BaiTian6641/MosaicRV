// SPDX-License-Identifier: Apache-2.0
// Two independent upstream producers. Payloads may change immediately after
// acceptance. No READY, response latency, or fairness assumptions are used.
module nc_axi(input wire clk_i);
  localparam NUM_CORES=2, NUM_BANKS=2, CORE_W=1, BANK_W=1, XLEN=64, PA_W=48, AXI_ID_W=4;
  reg started = 0;
  wire sys_rst_sync_c = !started;
  always @(posedge clk_i) started <= 1;
  (* anyseq *) logic cluster_bus_clamp_c, l2_cmo_req_ready_w;
  (* anyseq *) logic nc_poison_w;
  (* anyseq *) logic [1:0] core_dmem_req_we;
  wire [2:0] core_dmem_req_size [0:1];
  wire [1:0] core_dmem_req_pbmt [0:1];
  wire [63:0] core_dmem_req_addr [0:1], core_dmem_req_wdata [0:1];
  wire [7:0] core_dmem_req_wstrb [0:1];
  for (genvar c=0; c<2; c=c+1) begin: producer
    (* anyseq *) logic [63:0] address, data;
    (* anyseq *) logic [2:0] size;
    (* anyseq *) logic [7:0] mask;
    (* anyseq *) logic io;
    assign core_dmem_req_size[c] = size;
    assign core_dmem_req_pbmt[c] = io ? 2 : 1;
    assign core_dmem_req_addr[c] = address;
    assign core_dmem_req_wdata[c] = data;
    assign core_dmem_req_wstrb[c] = mask;
  end
`ifdef BEFORE
  `include "nc_before.svh"
`else
  `include "nc_fixed.svh"
`endif

  wire [1:0] take = nc_core_req_valid_c & nc_core_req_ready_w;
  wire [1:0] give = nc_core_rsp_valid_w & nc_core_rsp_ready_c;
  logic pending, hart, wr;
  logic [1:0] attr;
  logic [2:0] size;
  logic [63:0] addr, data;
  logic [7:0] strb;
  always @(posedge clk_i) begin
    if (!started) pending <= 0;
    else if (|take) begin
      pending <= 1;
      hart <= take[1];
      wr <= core_dmem_req_we[take[1]];
      attr <= core_dmem_req_pbmt[take[1]];
      size <= core_dmem_req_size[take[1]];
      addr <= core_dmem_req_addr[take[1]];
      data <= core_dmem_req_wdata[take[1]];
      strb <= core_dmem_req_wstrb[take[1]];
    end else if (|give) pending <= 0;
  end
  wire [3:0] bytes = 4'd1 << size;
  wire [7:0] mask = ((9'd1 << bytes) - 1) << addr[2:0];
  wire legal = size < 4 && !(|(addr[2:0] & (bytes - 1))) && (!wr || mask == strb);
  wire [3:0] cache = attr == 1 ? 2 : 0;
  wire own_r = axr_src_q == AX_SRC_NC && axr_state_q != AXR_IDLE;
  wire own_w = axw_src_q == AX_SRC_NC && axw_state_q != AXW_IDLE;
  wire ar = own_r && m_axi_arvalid_o;
  wire aw = own_w && m_axi_awvalid_o;
  wire w = own_w && m_axi_wvalid_o;
  wire r = own_r && m_axi_rvalid_i && m_axi_rready_o;
  wire b = own_w && m_axi_bvalid_i && m_axi_bready_o;
  wire [85:0] arp = {m_axi_arid_o,m_axi_araddr_o,m_axi_arsize_o,m_axi_arlen_o,
                      m_axi_arburst_o,m_axi_arlock_o,m_axi_arcache_o};
  wire [85:0] awp = {m_axi_awid_o,m_axi_awaddr_o,m_axi_awsize_o,m_axi_awlen_o,
                      m_axi_awburst_o,m_axi_awlock_o,m_axi_awcache_o};
  wire [72:0] wp = {m_axi_wdata_o,m_axi_wstrb_o,m_axi_wlast_o};
  wire [85:0] expected = {4'he,addr,size,8'd0,2'd1,1'b0,cache};
  wire [63:0] ret_data = nc_core_rsp_rdata_w[hart];

  always @(posedge clk_i) if (started) begin
`ifdef BEFORE
    // Separate witnesses for a real narrow transfer in each direction.
`ifdef WRITE
    if (aw && legal && size < 3 && addr[2:0] != 0) begin
      old_aw_addr: assert(m_axi_awaddr_o == addr);
      old_aw_size: assert(m_axi_awsize_o == size);
    end
`else
    if (ar && legal && size < 3 && addr[2:0] != 0) begin
      old_ar_addr: assert(m_axi_araddr_o == addr);
      old_ar_size: assert(m_axi_arsize_o == size);
    end
`endif
`elsif FLIGHT
    // Positive k-induction proof of Approved Option 1 (Committed-Offer Drain
    // Contract) across NC, SBA and L2 writes. Under -DW26_MUTANT_WITHDRAW_OFFERED_VALID,
    // the negative-control task `flight_mutant` MUST fail aw_owed/w_owed/l2_w_owed.
    assert(nc_state_q <= NC_RET && axr_state_q <= AXR_DATA && axw_state_q <= AXW_L2_ABORT);
    assert(pending == (nc_state_q != NC_IDLE));
    if (pending) assert({hart, wr} == {nc_core_q, nc_we_q});
    assert(take != 3 && give != 3);
    assert((own_r || nc_axi_r_v_q) == (nc_state_q == NC_AXI_WAIT && !wr));
    assert((own_w || nc_axi_b_v_q) == (nc_state_q == NC_AXI_WAIT && wr));
    assert(!(own_r && nc_axi_r_v_q) && !(own_w && nc_axi_b_v_q));
    if (axw_state_q == AXW_IDLE) begin
      assert(!axw_offered_q && !m_axi_awvalid_o && !m_axi_wvalid_o && !m_axi_bready_o);
    end
    if (axw_state_q == AXW_L2_ABORT) begin
      assert(axw_src_q == AX_SRC_L2 && !axw_offered_q && axw_aw_done_q);
      assert(!m_axi_awvalid_o && !m_axi_wvalid_o && !m_axi_bready_o);
    end
    if (axw_state_q == AXW_SEND) begin
      assert(!(axw_aw_done_q && axw_w_done_q));
      if (axw_aw_done_q || axw_w_done_q) assert(axw_offered_q);
    end
    if (axw_state_q == AXW_RESP) begin
      assert(axw_offered_q && axw_aw_done_q && axw_w_done_q);
      assert(!m_axi_awvalid_o && !m_axi_wvalid_o);
    end
    // Never offer a new/unoffered write under clamp; only committed offers drain.
    if (cluster_bus_clamp_c && (m_axi_awvalid_o || m_axi_wvalid_o))
      clamp_blocks_unoffered: assert(axw_offered_q);
    if (nc_axi_abort_c) assert(own_w && !axw_offered_q && !axw_aw_done_q && !axw_w_done_q);
    if (cm_sba_axi_abort_c) assert(axw_src_q == AX_SRC_SBA && axw_state_q == AXW_SEND &&
                                   !axw_offered_q && !axw_aw_done_q && !axw_w_done_q);
    if (l2_axi_abort_c) assert(axw_src_q == AX_SRC_L2 && axw_state_q == AXW_SEND &&
                               !axw_offered_q && !axw_aw_done_q && !axw_w_done_q);
    if ($past(started)) begin
      // Unconditional AXI4 A3.2.1 VALID & payload stability even when clamp asserts!
      if ($past(m_axi_awvalid_o && !m_axi_awready_i))
        aw_owed: assert(m_axi_awvalid_o && awp == $past(awp));
      if ($past(axw_src_q != AX_SRC_L2 && m_axi_wvalid_o && !m_axi_wready_i))
        w_owed: assert(m_axi_wvalid_o && wp == $past(wp));
      if ($past(axw_src_q == AX_SRC_L2 && m_axi_wvalid_o && !m_axi_wready_i))
        l2_w_owed: assert(axw_state_q == AXW_SEND && !axw_w_done_q && axw_offered_q &&
                          axw_allow_offer_c && (m_axi_wvalid_o == l2_axi_wvalid[axw_bank_q]));
      // Exact single completion & zero fabricated B responses.
      no_fab_b_nc:  assert(nc_axi_b_v_q  == $past(b));
      no_fab_b_sba: assert(sba_axi_b_v_q == ($past(axw_src_q == AX_SRC_SBA &&
                           axw_state_q == AXW_RESP && m_axi_bvalid_i && m_axi_bready_o) ||
                           $past(sba_axi_b_v_q && !cm_sba_axi_rsp_clr_c)));
      if ($past(cluster_bus_clamp_c && axw_state_q == AXW_IDLE))
        no_new_under_clamp: assert(!m_axi_awvalid_o && !m_axi_wvalid_o && !axw_offered_q);
    end
`else
    assert(nc_state_q <= NC_RET && axr_state_q <= AXR_DATA && axw_state_q <= AXW_L2_ABORT);
    assert(take != 3 && give != 3);
    assert((|take) == ((|nc_core_req_valid_c) && !pending));
    assert(pending == (nc_state_q != NC_IDLE));
    if (axr_state_q != AXR_DATA) assert(axr_beat_cnt_q == 8'd0);
    if (axw_state_q == AXW_IDLE) begin
      assert(!axw_offered_q && !m_axi_awvalid_o && !m_axi_wvalid_o && !m_axi_bready_o);
    end
    if (axw_state_q == AXW_L2_ABORT) begin
      assert(axw_src_q == AX_SRC_L2 && !axw_offered_q && axw_aw_done_q);
      assert(!m_axi_awvalid_o && !m_axi_wvalid_o && !m_axi_bready_o);
    end
    if (axw_state_q == AXW_SEND) begin
      assert(!(axw_aw_done_q && axw_w_done_q));
      if (axw_aw_done_q || axw_w_done_q) assert(axw_offered_q);
    end
    if (axw_state_q == AXW_RESP) begin
      assert(axw_offered_q && axw_aw_done_q && axw_w_done_q);
      assert(!m_axi_awvalid_o && !m_axi_wvalid_o);
    end
    if (pending) begin
      assert({hart,wr,attr,size,addr,data,strb} ==
             {nc_core_q,nc_we_q,nc_pbmt_q,nc_size_q,nc_addr_q,nc_wdata_q,nc_wstrb_q});
      assert(legal == nc_shape_ok_c);
      if (nc_state_q != NC_RET) assert(!nc_post_write_q);
      if (nc_state_q == NC_AXI_REQ || nc_state_q == NC_AXI_WAIT) assert(legal);
    end
    assert(nc_l2_cmo_v_c == (nc_state_q == NC_L2_CMO && legal));
    if (nc_state_q == NC_RET) begin
      assert(nc_core_rsp_valid_w == (2'b01 << hart));
      assert(ret_data == nc_rdata_q && nc_core_rsp_fault_w[hart] == nc_err_q);
    end else assert(nc_core_rsp_valid_w == 0);

    // At most one owner or one buffered response, never two. Other L2/SBA
    // traffic can contend for either direction throughout a transaction.
    assert((own_r || nc_axi_r_v_q) == (nc_state_q == NC_AXI_WAIT && !wr));
    assert((own_w || nc_axi_b_v_q) == (nc_state_q == NC_AXI_WAIT && wr));
    assert(!(own_r && nc_axi_r_v_q) && !(own_w && nc_axi_b_v_q));
    if (nc_axi_ack_c) assert(legal && nc_state_q == NC_AXI_REQ && !nc_poison_w && !(wr && cluster_bus_clamp_c));
    if (own_r) begin
      assert(arp == expected && !m_axi_arprot_o && !m_axi_arqos_o);
      assert(ar == (axr_state_q == AXR_ADDR));
      assert(m_axi_rready_o == (axr_state_q == AXR_DATA));
    end
    if (own_w) begin
      assert(axw_state_q != AXW_L2_ABORT);
      assert(awp == expected && !m_axi_awprot_o && !m_axi_awqos_o);
      assert({axw_aux_wdata_q,axw_aux_wstrb_q} == {data,mask});
      assert((axw_state_q == AXW_RESP) == (axw_aw_done_q && axw_w_done_q));
      if (axw_aw_done_q || axw_w_done_q) assert(axw_offered_q);
      assert(aw == (!axw_aw_done_q && (axw_offered_q || !cluster_bus_clamp_c)));
      assert(w == (!axw_w_done_q && (axw_offered_q || !cluster_bus_clamp_c)));
      if (w) assert(wp == {data,mask,1'b1});
      assert(m_axi_bready_o == (axw_state_q == AXW_RESP));
    end
    if (cluster_bus_clamp_c && (m_axi_awvalid_o || m_axi_wvalid_o)) assert(axw_offered_q);
    if (nc_axi_abort_c) assert(own_w && !axw_offered_q && !axw_aw_done_q && !axw_w_done_q);

    if ($past(started)) begin
      if ($past(nc_state_q == NC_L2_CMO && legal))
        assert(nc_state_q == ($past(l2_cmo_req_ready_w) ? NC_AXI_REQ : NC_L2_CMO));
      if ($past(nc_state_q == NC_L2_CMO && !legal ||
                nc_state_q == NC_AXI_REQ && (nc_poison_w || wr && cluster_bus_clamp_c) || nc_axi_abort_c))
        assert(nc_state_q == NC_RET && nc_err_q && !nc_rdata_q && !nc_post_write_q);
      if ($past(nc_state_q == NC_AXI_REQ && !nc_poison_w && !(wr && cluster_bus_clamp_c) && !nc_axi_ack_c))
        assert(nc_state_q == NC_AXI_REQ);
      if ($past(nc_axi_ack_c && !wr)) assert(ar);
      if ($past(nc_axi_ack_c && wr)) assert(own_w && !axw_offered_q);
      if ($past(ar && !m_axi_arready_i)) assert(ar && arp == $past(arp));
      if ($past(ar && m_axi_arready_i || own_r && m_axi_rready_o && !m_axi_rvalid_i))
        assert(own_r && m_axi_rready_o);
      if ($past(own_w && axw_state_q == AXW_SEND && !nc_axi_abort_c)) begin
        assert(own_w && axw_offered_q);
        assert(axw_aw_done_q == $past(axw_aw_done_q || (aw && m_axi_awready_i)));
        assert(axw_w_done_q == $past(axw_w_done_q || (w && m_axi_wready_i)));
      end
      // Unconditional AXI4 A3.2.1 VALID & payload stability (no clamp escape hatch!).
      if ($past(m_axi_awvalid_o && !m_axi_awready_i)) assert(m_axi_awvalid_o && awp == $past(awp));
      if ($past(w && !m_axi_wready_i)) assert(w && wp == $past(wp));
      if ($past(own_w && m_axi_bready_o && !m_axi_bvalid_i)) assert(own_w && m_axi_bready_o);
      assert(nc_axi_r_v_q == $past(r));
      assert(nc_axi_b_v_q == $past(b));
      if ($past(r)) begin
        assert(nc_axi_rdata_q == $past(m_axi_rdata_i));
        assert(nc_axi_rerr_q == $past((m_axi_rresp_i != 2'b00) || (m_axi_rid_i != 4'hE) || !m_axi_rlast_i));
      end
      if ($past(b)) begin
        assert(nc_axi_berr_q == $past((m_axi_bresp_i != 2'b00) || (m_axi_bid_i != 4'hE)));
      end
      // Distinct AXI slave error vs RID/BID/RLAST protocol error counters.
      if ($past(m_axi_rvalid_i && m_axi_rready_o && m_axi_rresp_i[1] && axi_slv_rerr_cnt_q != 16'hFFFF))
        assert(axi_slv_rerr_cnt_q == $past(axi_slv_rerr_cnt_q) + 16'd1);
      if ($past(m_axi_rvalid_i && m_axi_rready_o && !m_axi_rresp_i[1]))
        assert(axi_slv_rerr_cnt_q == $past(axi_slv_rerr_cnt_q));
      if ($past(m_axi_rvalid_i && m_axi_rready_o && (m_axi_rid_i != axr_exp_id_c) && axi_proto_rid_err_cnt_q != 16'hFFFF))
        assert(axi_proto_rid_err_cnt_q == $past(axi_proto_rid_err_cnt_q) + 16'd1);
      if ($past(m_axi_rvalid_i && m_axi_rready_o && (m_axi_rid_i == axr_exp_id_c)))
        assert(axi_proto_rid_err_cnt_q == $past(axi_proto_rid_err_cnt_q));
      if ($past(r && !m_axi_rlast_i && axi_proto_rlast_err_cnt_q != 16'hFFFF))
        assert(axi_proto_rlast_err_cnt_q == $past(axi_proto_rlast_err_cnt_q) + 16'd1);
      if ($past(r && m_axi_rlast_i))
        assert(axi_proto_rlast_err_cnt_q == $past(axi_proto_rlast_err_cnt_q));
      if ($past(m_axi_bvalid_i && m_axi_bready_o && m_axi_bresp_i[1] && axi_slv_berr_cnt_q != 16'hFFFF))
        assert(axi_slv_berr_cnt_q == $past(axi_slv_berr_cnt_q) + 16'd1);
      if ($past(m_axi_bvalid_i && m_axi_bready_o && !m_axi_bresp_i[1]))
        assert(axi_slv_berr_cnt_q == $past(axi_slv_berr_cnt_q));
      if ($past(m_axi_bvalid_i && m_axi_bready_o && (m_axi_bid_i != axw_exp_id_c) && axi_proto_bid_err_cnt_q != 16'hFFFF))
        assert(axi_proto_bid_err_cnt_q == $past(axi_proto_bid_err_cnt_q) + 16'd1);
      if ($past(m_axi_bvalid_i && m_axi_bready_o && (m_axi_bid_i == axw_exp_id_c)))
        assert(axi_proto_bid_err_cnt_q == $past(axi_proto_bid_err_cnt_q));
      if ($past(nc_axi_rsp_v_c)) begin
        assert(nc_state_q == NC_RET && nc_post_write_q == wr);
        assert(nc_err_q == $past(nc_poison_w || (nc_axi_r_v_q ? nc_axi_rerr_q : nc_axi_berr_q)));
        assert(ret_data == $past(nc_axi_r_v_q && !nc_poison_w ? nc_axi_rdata_q : 64'd0));
      end
      if ($past(nc_state_q == NC_RET && !(|give)))
        assert(nc_state_q == NC_RET && {ret_data,nc_err_q} == $past({ret_data,nc_err_q}));
      if ($past(|give)) assert(nc_state_q == NC_IDLE);
    end
`endif
  end
`ifdef FLIGHT_COVER
  // Witness every committed-offer drain phase under clamp + unoffered abort + recovery.
  logic f_saw_clamp_drain_q, f_saw_held_q, f_saw_after_aw_q, f_saw_after_w_q, f_saw_l2_burst_q;
  always @(posedge clk_i) begin
    if (!started) begin
      f_saw_clamp_drain_q <= 1'b0;
      f_saw_held_q        <= 1'b0;
      f_saw_after_aw_q    <= 1'b0;
      f_saw_after_w_q     <= 1'b0;
      f_saw_l2_burst_q    <= 1'b0;
    end else begin
      if (cluster_bus_clamp_c && aw && !m_axi_awready_i && w && !m_axi_wready_i) f_saw_held_q <= 1'b1;
      if (cluster_bus_clamp_c && own_w && axw_aw_done_q && w) f_saw_after_aw_q <= 1'b1;
      if (cluster_bus_clamp_c && own_w && axw_w_done_q && aw) f_saw_after_w_q <= 1'b1;
      if (cluster_bus_clamp_c && axw_src_q == AX_SRC_L2 && axw_state_q == AXW_SEND && axw_offered_q && m_axi_wvalid_o && !m_axi_wlast_o)
        f_saw_l2_burst_q <= 1'b1;
      if (cluster_bus_clamp_c && b) f_saw_clamp_drain_q <= 1'b1;
    end
  end
  always @(posedge clk_i) if (started) begin
    cover(f_saw_held_q && (|give) && !nc_err_q);
    cover(f_saw_after_aw_q && (|give) && !nc_err_q);
    cover(f_saw_after_w_q && (|give) && !nc_err_q);
    cover(f_saw_l2_burst_q && axw_src_q == AX_SRC_L2 && axw_state_q == AXW_RESP && m_axi_bvalid_i && m_axi_bready_o);
    cover(nc_axi_abort_c);
    cover(axw_state_q == AXW_L2_ABORT && axw_w_done_q && l2_axi_bready[axw_bank_q]);
    cover(f_saw_clamp_drain_q && !cluster_bus_clamp_c && (|give) && wr && !nc_err_q);
  end
`endif
`ifdef REACH
  for (genvar sz=0; sz<4; sz=sz+1)
    for (genvar off=0; off<8; off=off+(1<<sz))
      for (genvar a=1; a<=2; a=a+1)
        for (genvar store=0; store<2; store=store+1)
          always @(posedge clk_i) if (started)
            cover((|give) && !nc_err_q && size == sz && addr[2:0] == off && attr == a && wr == store);
  always @(posedge clk_i) if (started) begin
    cover(aw && m_axi_awready_i && w && !m_axi_wready_i);
    cover(aw && !m_axi_awready_i && w && m_axi_wready_i);
    cover(aw && m_axi_awready_i && w && m_axi_wready_i);
    cover(aw && !m_axi_awready_i && w && !m_axi_wready_i);
    cover(ar && !m_axi_arready_i);
    cover(own_r && m_axi_rready_o && !m_axi_rvalid_i);
    cover(own_w && m_axi_bready_o && !m_axi_bvalid_i);
    cover(nc_state_q == NC_RET && !(|give));
    cover(nc_l2_cmo_v_c && !l2_cmo_req_ready_w);
    cover(nc_axi_abort_c);
    cover(nc_state_q == NC_AXI_REQ && nc_poison_w && !wr);
    cover(nc_axi_r_v_q && nc_poison_w && !nc_axi_rerr_q);
    cover(nc_state_q == NC_RET && !legal && nc_err_q);
    cover(nc_state_q == NC_RET && legal && !wr && nc_err_q);
    cover(nc_post_write_q && nc_state_q == NC_RET && nc_err_q);
    cover(nc_state_q == NC_AXI_REQ && axr_found_c && !wr && hart);
    cover(nc_state_q == NC_AXI_REQ && axw_found_c && wr && !hart);
  end
`endif
endmodule
