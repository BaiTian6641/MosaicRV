// Appended inside the unmodified F2 bridge by run_w26_nc_formal.py.
// Downstream and upstream backpressure, FLR and payloads are unconstrained.
  reg f_started = 0;
  wire f_rd = rd_len_q == 0 && (rd_cache_q & 4'b1101) == 0;
  wire f_wr = wr_len_q == 0 && (wr_cache_q & 4'b1101) == 0;
  wire f_ar = s_axi_arvalid_i && s_axi_arready_o;
  wire f_aw = s_axi_awvalid_i && s_axi_awready_o;
  wire f_w = s_axi_wvalid_i && s_axi_wready_o;
  wire f_r = m_axi_rvalid_i && m_axi_rready_o;
  wire [63:0] f_lane = m_axi_wdata_o[64*wr_addr_q[5:3]+:64];
  wire [63:0] f_read = m_axi_rdata_i[64*rd_addr_q[5:3]+:64];
  wire [63:0] f_enables = {56'd0,s_axi_wstrb_i} << (8*wr_addr_q[5:3]);

  always @(posedge clk_i) begin
    f_started <= 1;
    assume(rst_ni == f_started);
    if (f_started) begin
      if (rd_len_q == 0) assert(rd_beat_q == 0);
      if (wr_len_q == 0) assert(wr_beat_q == 0);
      if (f_rd && m_axi_arvalid_o) begin
        ar_address: assert(m_axi_araddr_o == rd_addr_q);
        ar_size: assert(m_axi_arsize_o == rd_size_q);
        assert(!m_axi_arlen_o && m_axi_arcache_o == rd_cache_q);
      end
      if (f_wr && m_axi_awvalid_o) begin
        aw_address: assert(m_axi_awaddr_o == wr_addr_q);
        aw_size: assert(m_axi_awsize_o == wr_size_q);
        assert(!m_axi_awlen_o && m_axi_awcache_o == wr_cache_q);
      end
      if (rd_is_line64_q) begin
        assert(rd_len_q == 7);
        assert(m_axi_arsize_o == 6 && !m_axi_araddr_o[5:0] && !m_axi_arlen_o);
      end
      if (wr_is_line64_q) begin
        assert(wr_len_q == 7);
        assert(m_axi_awsize_o == 6 && !m_axi_awaddr_o[5:0] && !m_axi_awlen_o);
      end
      if (f_wr && wr_state_q == WR_COLLECT) assert(!wr_line_strb_q);
      if (f_rd && s_axi_rvalid_o) assert(s_axi_rdata_o == rd_line_buf_q[64*rd_addr_q[5:3]+:64]);
      if ($past(f_started)) begin
        if ($past(f_ar)) begin
          assert(m_axi_arvalid_o);
          assert({rd_addr_q,rd_len_q,rd_size_q,rd_cache_q} ==
                 $past({s_axi_araddr_i,s_axi_arlen_i,s_axi_arsize_i,s_axi_arcache_i}));
          assert(rd_is_line64_q == $past(ar_is_line64_c));
        end
        if ($past(f_aw)) begin
          assert(wr_state_q == WR_COLLECT);
          assert({wr_addr_q,wr_len_q,wr_size_q,wr_cache_q} ==
                 $past({s_axi_awaddr_i,s_axi_awlen_i,s_axi_awsize_i,s_axi_awcache_i}));
          assert(wr_is_line64_q == $past(aw_is_line64_c));
        end
        if ($past(wr_state_q == WR_COLLECT && !flr_quiesce_i))
          assert({wr_addr_q,wr_len_q,wr_size_q,wr_cache_q} ==
                 $past({wr_addr_q,wr_len_q,wr_size_q,wr_cache_q}));
        if ($past(f_wr && f_w)) begin
          assert(m_axi_awvalid_o && m_axi_wvalid_o && m_axi_wlast_o);
          assert(m_axi_wstrb_o == $past(f_enables) && f_lane == $past(s_axi_wdata_i));
        end
        if ($past(f_rd && f_r && !flr_quiesce_i) && !flr_quiesce_i) begin
          assert(s_axi_rvalid_o && s_axi_rlast_o && s_axi_rdata_o == $past(f_read));
          assert(s_axi_rresp_o == $past(m_axi_rresp_i));
        end
        if ($past(m_axi_arvalid_o && !m_axi_arready_i))
          assert(m_axi_arvalid_o && $stable({m_axi_araddr_o,m_axi_arsize_o,m_axi_arcache_o}));
        if ($past(m_axi_awvalid_o && !m_axi_awready_i))
          assert(m_axi_awvalid_o && $stable({m_axi_awaddr_o,m_axi_awsize_o,m_axi_awcache_o}));
        if ($past(m_axi_wvalid_o && !m_axi_wready_i))
          assert(m_axi_wvalid_o && $stable({m_axi_wdata_o,m_axi_wstrb_o,m_axi_wlast_o}));
      end
      cover(f_rd && s_axi_rvalid_o && rd_addr_q[5:0]==63 && rd_size_q==0);
      cover(f_wr && m_axi_awvalid_o && wr_addr_q[5:0]==62 && wr_size_q==1 && m_axi_wstrb_o==64'hc000000000000000);
      cover(rd_is_line64_q && m_axi_arvalid_o);
      cover(wr_is_line64_q && m_axi_awvalid_o && wr_beat_q == 7);
    end
  end
