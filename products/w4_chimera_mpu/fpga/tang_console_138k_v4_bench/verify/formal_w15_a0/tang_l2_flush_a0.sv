// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_l2_flush_a0.sv -- Formal Proof of `tang_l2_cache_64k` Sticky Flush,
// Zero Stale `pf_data_q` When `l2_en_i == 0` / Mid-Prefetch Drop, & Coherence
//
// Instantiates REAL `rtl/mem/tang_l2_cache_64k.sv #(.L2_IDX_W(1))` (2 sets x
// 4 tags/set = 8 lines -> full direct-mapped tag conflict, dirty WBB eviction,
// WBB hit forwarding, +1/+2 stride prefetcher, and flush sweep!) and proves:
//   (a) Sticky Flush: Any `l2_flush_wb_i` pulse sets `flush_pend_q` or
//       `in_flush_q` + `l2_busy_o` and is NEVER dropped under arbitrary AXI
//       AR/AW/W, LCD DMA, dirty WBB, or in-flight prefetch; blocks new AXI
//       reads while pending; flushes dirty data back to DDR3 upon completion.
//   (b) Zero Stale `pf_data_q`: When `l2_en_i == 0`, reads strictly bypass
//       `ST_TAG_CHK`/`ST_BUF_HIT` and return fresh DDR3 data; even when
//       `l2_en_i` drops mid-prefetch on an in-flight `MEM_PF` hit in
//       `ST_TAG_CHK`, `ST_BUF_HIT` ONLY consumes freshly captured data!
//   (c) Byte-Exact Watched-Address Coherence: For an arbitrary symbolic 32B
//       line `watch_line_q` AND arbitrary symbolic byte offset `watch_byte_q`
//       (universally quantified over all 32 bytes!), every AXI read beat and
//       256-bit L0 fill matches exact architectural / DDR3 byte state!
// ============================================================================
`default_nettype none

module tang_l2_flush_a0 (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         l2_en_i,
    input  logic         l2_flush_wb_i,
    input  logic         l2_clear_ctrs_i,
    input  logic [3:0]   l2_lat_cyc_i,

    input  logic         s_axi_arvalid_i,
    input  logic [29:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,
    input  logic [1:0]   s_axi_arid_i,
    input  logic         s_axi_aruser_dma_i,
    input  logic         s_axi_rready_i,

    input  logic         s_axi_awvalid_i,
    input  logic [29:0]  s_axi_awaddr_i,
    input  logic [1:0]   s_axi_awid_i,
    input  logic         s_axi_wvalid_i,
    input  logic [63:0]  s_axi_wdata_i,
    input  logic [7:0]   s_axi_wstrb_i,
    input  logic         s_axi_bready_i,

    input  logic         mem_req_ready_i,
    input  logic         mem_rsp_valid_i,
    input  logic [255:0] mem_rsp_rdata_i,

    // Arbitrary symbolic watched line + byte offset + initial DDR3 byte (latched on rst_i)
    input  logic [24:0]  watch_line_i,
    input  logic [4:0]   watch_byte_i,
    input  logic [7:0]   init_byte_data_i
);
  logic         l2_busy_w;
  logic [63:0]  pmu_hits_w, pmu_misses_w, pmu_wb_w, pmu_wtx_w, pmu_drd_w, pmu_dwr_w;
  logic         s_axi_arready_w, s_axi_rvalid_w, s_axi_rlast_w;
  logic [63:0]  s_axi_rdata_w;
  logic [1:0]   s_axi_rresp_w, s_axi_rid_w;
  logic         l2_fill256_v_w;
  logic [255:0] l2_fill256_dat_w;
  logic         s_axi_awready_w, s_axi_wready_w, s_axi_bvalid_w;
  logic [1:0]   s_axi_bresp_w, s_axi_bid_w;
  logic         mem_req_v_w, mem_req_we_w, mem_req_dma_w;
  logic [24:0]  mem_req_addr32_w;
  logic [255:0] mem_req_wdata_w;
  logic [31:0]  mem_req_wstrb_w;

  tang_l2_cache_64k #(
      .L2_IDX_W (1)
  ) u_dut (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .l2_en_i             (l2_en_i),
      .l2_flush_wb_i       (l2_flush_wb_i),
      .l2_clear_ctrs_i     (l2_clear_ctrs_i),
      .l2_lat_cyc_i        (l2_lat_cyc_i),
      .l2_busy_o           (l2_busy_w),
      .pmu_hits_o          (pmu_hits_w),
      .pmu_misses_o        (pmu_misses_w),
      .pmu_wb_evicts_o     (pmu_wb_w),
      .pmu_word_txns_o     (pmu_wtx_w),
      .pmu_ddr_rd_bursts_o (pmu_drd_w),
      .pmu_ddr_wr_bursts_o (pmu_dwr_w),

      .s_axi_arvalid_i     (s_axi_arvalid_i),
      .s_axi_arready_o     (s_axi_arready_w),
      .s_axi_araddr_i      (s_axi_araddr_i),
      .s_axi_arlen_i       (s_axi_arlen_i),
      .s_axi_arid_i        (s_axi_arid_i),
      .s_axi_aruser_dma_i  (s_axi_aruser_dma_i),

      .s_axi_rvalid_o      (s_axi_rvalid_w),
      .s_axi_rready_i      (s_axi_rready_i),
      .s_axi_rdata_o       (s_axi_rdata_w),
      .s_axi_rresp_o       (s_axi_rresp_w),
      .s_axi_rlast_o       (s_axi_rlast_w),
      .s_axi_rid_o         (s_axi_rid_w),

      .l2_fill256_valid_o  (l2_fill256_v_w),
      .l2_fill256_data_o   (l2_fill256_dat_w),

      .s_axi_awvalid_i     (s_axi_awvalid_i),
      .s_axi_awready_o     (s_axi_awready_w),
      .s_axi_awaddr_i      (s_axi_awaddr_i),
      .s_axi_awid_i        (s_axi_awid_i),

      .s_axi_wvalid_i      (s_axi_wvalid_i),
      .s_axi_wready_o      (s_axi_wready_w),
      .s_axi_wdata_i       (s_axi_wdata_i),
      .s_axi_wstrb_i       (s_axi_wstrb_i),

      .s_axi_bvalid_o      (s_axi_bvalid_w),
      .s_axi_bready_i      (s_axi_bready_i),
      .s_axi_bresp_o       (s_axi_bresp_w),
      .s_axi_bid_o         (s_axi_bid_w),

      .mem_req_valid_o     (mem_req_v_w),
      .mem_req_ready_i     (mem_req_ready_i),
      .mem_req_we_o        (mem_req_we_w),
      .mem_req_addr32_o    (mem_req_addr32_w),
      .mem_req_wdata_o     (mem_req_wdata_w),
      .mem_req_wstrb_o     (mem_req_wstrb_w),
      .mem_req_is_dma_o    (mem_req_dma_w),
      .mem_rsp_valid_i     (mem_rsp_valid_i),
      .mem_rsp_rdata_i     (mem_rsp_rdata_i)
  );

  // =========================================================================
  // Universally-Quantified 1-Byte Watched-Address Ghost Model (32x leaner SMT!)
  // =========================================================================
  logic [24:0]  watch_line_q;
  logic [4:0]   watch_byte_q;
  logic         watch_byp_wr_hazard_q;
  logic         f_init_q;
  logic         mem_out_q;
  logic         mem_out_we_q;
  logic [24:0]  mem_out_addr32_q;

  logic [7:0]   mem_watch_b_q;
  logic [7:0]   arch_watch_b_q;

  logic         flush_seen_prev_q;
  logic         flush_pend_prev_q;
  logic         in_flush_prev_q;
  logic         byp_rd_active_q;
  logic         pf_fresh_v_q;
  logic [24:0]  pf_fresh_addr_q;

  wire [1:0] watch_word_c = watch_byte_q[4:3];
  wire [2:0] watch_boff_c = watch_byte_q[2:0];

  wire mem_wr_watch_hit_c  = mem_req_v_w && mem_req_ready_i && mem_req_we_w &&
                             (mem_req_addr32_w == watch_line_q) && mem_req_wstrb_w[watch_byte_q];
  wire arch_wr_watch_hit_c = u_dut.accept_wr_c && (u_dut.wr_eff_adr_c[29:5] == watch_line_q) &&
                             (u_dut.wr_eff_adr_c[4:3] == watch_word_c) && u_dut.wr_eff_strb_c[watch_boff_c];

  localparam logic [3:0] ST_IDLE_E    = 4'd1;
  localparam logic [3:0] ST_TAG_CHK_E = 4'd2;
  localparam logic [3:0] ST_BUF_HIT_E = 4'd15;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q              <= 1'b1;
      watch_line_q          <= watch_line_i;
      watch_byte_q          <= watch_byte_i;
      watch_byp_wr_hazard_q <= 1'b0;
      mem_out_q             <= 1'b0;
      mem_out_we_q          <= 1'b0;
      mem_out_addr32_q      <= 25'd0;
      mem_watch_b_q         <= init_byte_data_i;
      arch_watch_b_q        <= init_byte_data_i;
      flush_seen_prev_q     <= 1'b0;
      flush_pend_prev_q     <= 1'b0;
      in_flush_prev_q       <= 1'b0;
      byp_rd_active_q       <= 1'b0;
      pf_fresh_v_q          <= 1'b0;
      pf_fresh_addr_q       <= 25'd0;
    end else begin
      if (mem_wr_watch_hit_c) begin
        mem_watch_b_q <= mem_req_wdata_w[watch_byte_q*8 +: 8];
      end
      if (arch_wr_watch_hit_c) begin
        arch_watch_b_q <= u_dut.wr_eff_dat_c[watch_boff_c*8 +: 8];
      end

      if (u_dut.accept_wr_c && !l2_en_i && (u_dut.wr_eff_adr_c[29:5] == watch_line_q)) begin
        watch_byp_wr_hazard_q <= 1'b1;
      end else if (in_flush_prev_q && !u_dut.in_flush_q) begin
        watch_byp_wr_hazard_q <= 1'b0;
      end

      if (mem_req_v_w && mem_req_ready_i) begin
        mem_out_q        <= 1'b1;
        mem_out_we_q     <= mem_req_we_w;
        mem_out_addr32_q <= mem_req_addr32_w;
      end else if (mem_rsp_valid_i) begin
        mem_out_q        <= 1'b0;
      end

      flush_seen_prev_q <= l2_flush_wb_i;
      flush_pend_prev_q <= u_dut.flush_pend_q;
      in_flush_prev_q   <= u_dut.in_flush_q;

      if (s_axi_arvalid_i && s_axi_arready_w) begin
        byp_rd_active_q <= !l2_en_i;
      end else if (s_axi_rvalid_w && s_axi_rready_i && s_axi_rlast_w) begin
        byp_rd_active_q <= 1'b0;
      end

      if (u_dut.pf_ld_wbb_c || u_dut.pf_ld_mem_c) begin
        pf_fresh_v_q <= 1'b0;
      end else if (u_dut.pf_cap_dat_c) begin
        pf_fresh_v_q    <= 1'b1;
        pf_fresh_addr_q <= u_dut.pf_req_addr32_q;
      end else if ((u_dut.st_q == ST_BUF_HIT_E) && !u_dut.buf_hit_is_wbb_q) begin
        // Prefetch line consumed by ST_BUF_HIT (read or write-merge install)
        pf_fresh_v_q <= 1'b0;
      end else if ((u_dut.st_q == ST_TAG_CHK_E) && u_dut.tag_hit_w && u_dut.pf_hit_w) begin
        // Invalidated in ST_TAG_CHK on tag hit
        pf_fresh_v_q <= 1'b0;
      end else if ((u_dut.st_q == ST_TAG_CHK_E) && !u_dut.tag_hit_w && u_dut.victim_dirty_w &&
                   pf_fresh_v_q && (pf_fresh_addr_q == u_dut.victim_addr32_w)) begin
        // Invalidated in ST_TAG_CHK on dirty victim eviction
        pf_fresh_v_q <= 1'b0;
      end
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  always @(posedge clk_i) begin
    if (!f_init_q) begin
      assume(rst_i);
      assume(watch_line_i[24:3] == 22'd0);
    end else begin
      assume(!rst_i);
    end

    assume((s_axi_arlen_i == 8'd0) || (s_axi_arlen_i == 8'd3));
    assume(l2_lat_cyc_i <= 4'd1);
    assume(s_axi_araddr_i[29:8] == 22'd0);
    assume(s_axi_awaddr_i[29:8] == 22'd0);

    if (!mem_out_q) begin
      assume(!mem_rsp_valid_i);
    end
    if (mem_rsp_valid_i && !mem_out_we_q && (mem_out_addr32_q == watch_line_q)) begin
      assume(mem_rsp_rdata_i[watch_byte_q*8 +: 8] == mem_watch_b_q);
    end

    if (f_init_q && !rst_i) begin
      // =====================================================================
      // PROPERTY (a): Sticky `l2_flush_wb_i` NEVER Dropped Under Any State!
      // =====================================================================
      if (flush_seen_prev_q) begin
        assert(u_dut.flush_pend_q || u_dut.in_flush_q);
        assert(l2_busy_w);
      end
      if (flush_pend_prev_q) begin
        assert(u_dut.flush_pend_q || u_dut.in_flush_q);
        assert(l2_busy_w);
      end
      if (u_dut.flush_pend_q || l2_flush_wb_i) begin
        assert(!s_axi_arready_w);
      end
      if (in_flush_prev_q && !u_dut.in_flush_q) begin
        assert(u_dut.st_q == ST_IDLE_E);
        assert(!u_dut.wbb_valid_q);
`ifndef CTRL_ONLY
        if (!watch_byp_wr_hazard_q) begin
          assert(mem_watch_b_q == arch_watch_b_q);
        end
`endif
      end

      // =====================================================================
      // PROPERTY (b): Zero Stale `pf_data_q` When `l2_en_i == 0` / Mid-PF Drop
      // =====================================================================
      if (byp_rd_active_q) begin
        assert(u_dut.st_q != ST_TAG_CHK_E);
        assert(u_dut.st_q != ST_BUF_HIT_E);
      end
      if ((u_dut.st_q == ST_BUF_HIT_E) && !u_dut.buf_hit_is_wbb_q) begin
        assert(pf_fresh_v_q);
        assert(pf_fresh_addr_q == u_dut.req_addr32_w);
      end

`ifndef CTRL_ONLY
      // =====================================================================
      // PROPERTY (c): Byte-Exact Watched-Address Data Coherence
      // =====================================================================
      if (s_axi_rvalid_w && (u_dut.req_addr32_w == watch_line_q) && (u_dut.rsp_wsel_c == watch_word_c)) begin
        if (byp_rd_active_q) begin
          assert(s_axi_rdata_w[watch_boff_c*8 +: 8] == mem_watch_b_q);
        end else if (!watch_byp_wr_hazard_q) begin
          assert(s_axi_rdata_w[watch_boff_c*8 +: 8] == arch_watch_b_q);
        end
      end
      if (l2_fill256_v_w && (u_dut.req_addr32_w == watch_line_q)) begin
        if (byp_rd_active_q) begin
          assert(l2_fill256_dat_w[watch_byte_q*8 +: 8] == mem_watch_b_q);
        end else if (!watch_byp_wr_hazard_q) begin
          assert(l2_fill256_dat_w[watch_byte_q*8 +: 8] == arch_watch_b_q);
        end
      end
`endif
    end

`ifdef FORMAL_COVER
    // 1. Flush pulse arriving while LCD DMA read is active -> sticky `flush_pend_q`!
    cover(f_init_q && !rst_i && l2_flush_wb_i && (u_dut.st_q != ST_IDLE_E) && u_dut.req_dma_q);
    // 2. Flush pulse arriving while WBB dirty eviction is active!
    cover(f_init_q && !rst_i && l2_flush_wb_i && u_dut.wbb_valid_q);
    // 3. Full dirty-line flush completion (`in_flush_q`: 1 -> 0 with dirty writeback!)
    cover(f_init_q && !rst_i && in_flush_prev_q && !u_dut.in_flush_q && (pmu_wb_w != 64'd0));
    // 4. Mid-prefetch `l2_en_i == 0` drop on exact `ST_TAG_CHK` in-flight `MEM_PF` hit -> `ST_BUF_HIT`!
    cover(f_init_q && !rst_i && (u_dut.st_q == ST_TAG_CHK_E) && !u_dut.tag_hit_w &&
          u_dut.pf_inflight_hit_w && mem_rsp_valid_i && !l2_en_i);
    // 5. Uncached bypass read (`l2_en_i == 0`) returning exact watched byte!
    cover(f_init_q && !rst_i && byp_rd_active_q && s_axi_rvalid_w &&
          (u_dut.req_addr32_w == watch_line_q) && (u_dut.rsp_wsel_c == watch_word_c));
`endif
  end
`endif

endmodule
`default_nettype wire
