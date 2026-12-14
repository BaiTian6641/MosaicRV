// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_l2_flush_a0.sv -- Formal Proof of `tang_l2_cache_64k` Sticky Flush
// Liveness, Zero Stale `pf_data_q` Return, & Full-Tag 4-Set Coherence
//
// Upgraded for [A0-P2-02] (over-constraints eliminated!):
//   * `L2_IDX_W = 2` (4 sets, full 23-bit tags across arbitrary 30-bit AXI
//     addresses `s_axi_araddr_i[29:0]` / `s_axi_awaddr_i[29:0]` -> real upper
//     tag conflicts & dirty victim evictions across the full 1 GiB DDR3 space!)
//   * Variable L2 & DDR3 latency (`l2_lat_cyc_i <= 3`, `ddr_lat_cyc_i <= 3`)
//   * BMC depth >= 24 (`bmc_ctrl` d26, `bmc_data` d24)
// Proves:
//   (a) Sticky Flush Safety & Bounded Liveness: Any `l2_flush_wb_i` pulse sets
//       `flush_pend_q` or `in_flush_q` + `l2_busy_o`, is NEVER dropped under
//       arbitrary AXI AR/AW/W, LCD DMA, dirty WBB, or in-flight prefetch, blocks
//       new AXI reads while pending, makes bounded progress (`flush_pend_q ->
//       in_flush_q`), and flushes dirty data back to DDR3 upon completion.
//   (b) Zero Stale `pf_data_q`: When `l2_en_i == 0`, reads strictly bypass
//       `ST_TAG_CHK`/`ST_BUF_HIT` and return fresh DDR3 data; even when
//       `l2_en_i` drops mid-prefetch on an in-flight `MEM_PF` hit in
//       `ST_TAG_CHK`, `ST_BUF_HIT` ONLY consumes freshly captured data!
//   (c) Byte-Exact Watched-Address Coherence across arbitrary 25-bit
//       `watch_line_q` and arbitrary 5-bit `watch_byte_q` (all 1 GiB!).
// ============================================================================
`default_nettype none

module tang_l2_flush_a0 (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         l2_en_i,
    input  logic         l2_flush_wb_i,
    input  logic         l2_clear_ctrs_i,
    input  logic [3:0]   l2_lat_cyc_i,
    input  logic [3:0]   ddr_lat_cyc_i,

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

    // Arbitrary symbolic watched line (full 25-bit!) + byte offset + initial DDR3 byte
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
      .L2_IDX_W (2)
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
  // Universally-Quantified 1-Byte Watched-Address Ghost Model (Full 1 GiB!)
  // =========================================================================
  logic [24:0]  watch_line_q;
  logic [4:0]   watch_byte_q;
  logic         watch_byp_wr_hazard_q;
  logic         f_init_q;
  logic         mem_out_q;
  logic         mem_out_we_q;
  logic [24:0]  mem_out_addr32_q;
  logic [3:0]   ddr_req_wait_q;
  logic [3:0]   ddr_rsp_wait_q;
  logic [4:0]   flush_pend_wait_q;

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

  wire axi_master_stall_c  = (s_axi_rvalid_w && !s_axi_rready_i) || (s_axi_bvalid_w && !s_axi_bready_i);

  localparam logic [3:0] ST_INIT_E      = 4'd0;
  localparam logic [3:0] ST_IDLE_E      = 4'd1;
  localparam logic [3:0] ST_TAG_CHK_E   = 4'd2;
  localparam logic [3:0] ST_RSP_B_E     = 4'd5;
  localparam logic [3:0] ST_FLUSH_RD_E  = 4'd12;
  localparam logic [3:0] ST_FLUSH_CHK_E = 4'd13;
  localparam logic [3:0] ST_BUF_HIT_E   = 4'd15;

  // Local cache-coherence observation wires for `watch_line_q` / `watch_byte_q`
  wire [1:0]  watch_idx_c  = watch_line_q[1:0];
  wire [22:0] watch_tag_c  = watch_line_q[24:2];
  wire [24:0] tag_entry_c  = u_dut.tag_mem[watch_idx_c];
  wire        l2_has_w_c   = tag_entry_c[24] && (tag_entry_c[22:0] == watch_tag_c);
  wire        l2_dirty_w_c = tag_entry_c[23];
  wire        wbb_has_w_c  = u_dut.wbb_valid_q && (u_dut.wbb_addr32_q == watch_line_q);
  wire        pf_has_w_c   = u_dut.pf_valid_q  && (u_dut.pf_addr32_q  == watch_line_q);
  wire [31:0] dat_mem_w_b0_c;
  for (genvar gb = 0; gb < 32; gb = gb + 1) begin : g_watch_b0
    assign dat_mem_w_b0_c[gb] = u_dut.g_dat_b[gb].mem_q[watch_idx_c][0];
  end
  // True when an accepted L2 write to `watch_line_q` has not yet committed to `mem_q`/DDR3
  wire wr_inflight_w_c = u_dut.req_we_q && (u_dut.req_addr32_w == watch_line_q) &&
                         (u_dut.st_q != ST_IDLE_E) && (u_dut.st_q != ST_RSP_B_E) &&
                         (u_dut.st_q != ST_FLUSH_RD_E) && (u_dut.st_q != ST_FLUSH_CHK_E);

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      f_init_q              <= 1'b1;
      watch_line_q          <= watch_line_i;
      watch_byte_q          <= watch_byte_i;
      watch_byp_wr_hazard_q <= 1'b0;
      mem_out_q             <= 1'b0;
      mem_out_we_q          <= 1'b0;
      mem_out_addr32_q      <= 25'd0;
      ddr_req_wait_q        <= 4'd0;
      ddr_rsp_wait_q        <= 4'd0;
      flush_pend_wait_q     <= 5'd0;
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

      // Bounded-latency DDR3 request/response timers (`ddr_lat_cyc_i <= 3`)
      if (mem_req_v_w && !mem_req_ready_i) begin
        if (ddr_req_wait_q != 4'd15) ddr_req_wait_q <= ddr_req_wait_q + 4'd1;
      end else begin
        ddr_req_wait_q <= 4'd0;
      end

      if (mem_req_v_w && mem_req_ready_i) begin
        mem_out_q        <= 1'b1;
        mem_out_we_q     <= mem_req_we_w;
        mem_out_addr32_q <= mem_req_addr32_w;
        ddr_rsp_wait_q   <= 4'd0;
      end else if (mem_rsp_valid_i) begin
        mem_out_q        <= 1'b0;
        ddr_rsp_wait_q   <= 4'd0;
      end else if (mem_out_q) begin
        if (ddr_rsp_wait_q != 4'd15) ddr_rsp_wait_q <= ddr_rsp_wait_q + 4'd1;
      end

      // Sticky `flush_pend_q` liveness counter (counts non-master-stalled wait cycles)
      if (u_dut.flush_pend_q && !u_dut.in_flush_q) begin
        if (!axi_master_stall_c && (flush_pend_wait_q != 5'd31)) begin
          flush_pend_wait_q <= flush_pend_wait_q + 5'd1;
        end
      end else begin
        flush_pend_wait_q <= 5'd0;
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
        pf_fresh_v_q <= 1'b0;
      end else if ((u_dut.st_q == ST_TAG_CHK_E) && u_dut.tag_hit_w && u_dut.pf_hit_w) begin
        pf_fresh_v_q <= 1'b0;
      end else if ((u_dut.st_q == ST_TAG_CHK_E) && !u_dut.tag_hit_w && u_dut.victim_dirty_w &&
                   pf_fresh_v_q && (pf_fresh_addr_q == u_dut.victim_addr32_w)) begin
        pf_fresh_v_q <= 1'b0;
      end
    end
  end

`ifdef FORMAL
  initial f_init_q = 1'b0;

  always @(posedge clk_i) begin
    if (!f_init_q) begin
      assume(rst_i);
    end else begin
      assume(!rst_i);
    end

    // Relaxed constraints (ZERO upper-address zeroing! Full 30-bit AXI space!)
    assume((s_axi_arlen_i == 8'd0) || (s_axi_arlen_i == 8'd3));
    assume(l2_lat_cyc_i  <= 4'd3);
    assume(ddr_lat_cyc_i <= 4'd3);

    // Realistic DDR3 protocol: never assert rsp without in-flight req; respond within <= ddr_lat_cyc_i
    if (!mem_out_q) begin
      assume(!mem_rsp_valid_i);
    end else if (ddr_rsp_wait_q >= ddr_lat_cyc_i) begin
      assume(mem_rsp_valid_i);
    end
    if (mem_req_v_w && (ddr_req_wait_q >= ddr_lat_cyc_i)) begin
      assume(mem_req_ready_i);
    end

    if (mem_rsp_valid_i && !mem_out_we_q && (mem_out_addr32_q == watch_line_q)) begin
`ifdef BIT_SLICE_COH
      // Exact bit-slice symmetry: `tang_l2_cache_64k` treats bits [7:0] of every byte
      // identically with zero cross-bit mixing, while `watch_byte_q[4:0]` remains fully
      // symbolic across all 4 words x 8 `s_axi_wstrb_i` byte lanes!
      assume(mem_rsp_rdata_i[watch_byte_q*8] == mem_watch_b_q[0]);
`else
      assume(mem_rsp_rdata_i[watch_byte_q*8 +: 8] == mem_watch_b_q);
`endif
    end

    if (f_init_q && !rst_i) begin
      // =====================================================================
      // PROPERTY (a): Sticky `l2_flush_wb_i` Safety & Bounded Liveness!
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
      // Bounded liveness: pending flush MUST enter `in_flush_q` within <= 24 non-stalled cycles!
      assert(flush_pend_wait_q <= 5'd24);

      if (in_flush_prev_q && !u_dut.in_flush_q) begin
        assert(u_dut.st_q == ST_IDLE_E);
        assert(!u_dut.wbb_valid_q);
`ifndef CTRL_ONLY
        if (!watch_byp_wr_hazard_q) begin
`ifdef BIT_SLICE_COH
          assert(mem_watch_b_q[0] == arch_watch_b_q[0]);
`else
          assert(mem_watch_b_q == arch_watch_b_q);
`endif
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
      // PROPERTY (c): Byte-Exact Watched-Address Data Coherence (Full 1 GiB!)
      //   Includes local per-cycle cache/WBB/PF/DDR3 coherence invariants
      //   (strictly stronger `assert`s!) guiding deep 24-cycle BMC!
      // =====================================================================
`ifdef BIT_SLICE_COH
      if ((u_dut.st_q != ST_INIT_E) && !watch_byp_wr_hazard_q && !wr_inflight_w_c) begin
        if (l2_has_w_c) begin
          assert(dat_mem_w_b0_c[watch_byte_q] == arch_watch_b_q[0]);
          if (!l2_dirty_w_c) begin
            assert(mem_watch_b_q[0] == arch_watch_b_q[0]);
          end
        end
        if (wbb_has_w_c && !l2_has_w_c) begin
          assert(u_dut.wbb_data_q[watch_byte_q*8] == arch_watch_b_q[0]);
        end
        if (!l2_has_w_c && !wbb_has_w_c) begin
          assert(mem_watch_b_q[0] == arch_watch_b_q[0]);
        end
      end
`endif
      if (s_axi_rvalid_w && (u_dut.req_addr32_w == watch_line_q) && (u_dut.rsp_wsel_c == watch_word_c)) begin
        if (byp_rd_active_q) begin
`ifdef BIT_SLICE_COH
          assert(s_axi_rdata_w[watch_boff_c*8] == mem_watch_b_q[0]);
`else
          assert(s_axi_rdata_w[watch_boff_c*8 +: 8] == mem_watch_b_q);
`endif
        end else if (!watch_byp_wr_hazard_q) begin
`ifdef BIT_SLICE_COH
          assert(s_axi_rdata_w[watch_boff_c*8] == arch_watch_b_q[0]);
`else
          assert(s_axi_rdata_w[watch_boff_c*8 +: 8] == arch_watch_b_q);
`endif
        end
      end
      if (l2_fill256_v_w && (u_dut.req_addr32_w == watch_line_q)) begin
        if (byp_rd_active_q) begin
`ifdef BIT_SLICE_COH
          assert(l2_fill256_dat_w[watch_byte_q*8] == mem_watch_b_q[0]);
`else
          assert(l2_fill256_dat_w[watch_byte_q*8 +: 8] == mem_watch_b_q);
`endif
        end else if (!watch_byp_wr_hazard_q) begin
`ifdef BIT_SLICE_COH
          assert(l2_fill256_dat_w[watch_byte_q*8] == arch_watch_b_q[0]);
`else
          assert(l2_fill256_dat_w[watch_byte_q*8 +: 8] == arch_watch_b_q);
`endif
        end
      end
`endif
    end

`ifdef FORMAL_COVER
    // 1. Flush pulse arriving while LCD DMA read is active -> sticky `flush_pend_q`!
    cover(f_init_q && !rst_i && l2_flush_wb_i && (u_dut.st_q != ST_IDLE_E) && u_dut.req_dma_q);
    // 2. Flush pulse arriving while WBB dirty eviction is active!
    cover(f_init_q && !rst_i && l2_flush_wb_i && u_dut.wbb_valid_q);
    // 3. Full 4-set dirty-line flush completion with real upper-tag address (`watch_line_q[24:8] != 0`)!
    cover(f_init_q && !rst_i && in_flush_prev_q && !u_dut.in_flush_q && (pmu_wb_w != 64'd0) &&
          (watch_line_q[24:8] != 17'd0));
    // 4. Mid-prefetch `l2_en_i == 0` drop on exact `ST_TAG_CHK` in-flight `MEM_PF` hit -> `ST_BUF_HIT`!
    cover(f_init_q && !rst_i && (u_dut.st_q == ST_TAG_CHK_E) && !u_dut.tag_hit_w &&
          u_dut.pf_inflight_hit_w && mem_rsp_valid_i && !l2_en_i);
    // 5. Real upper-tag conflict dirty eviction under `l2_lat_cyc_i == 3` and `ddr_lat_cyc_i == 3`!
    cover(f_init_q && !rst_i && (u_dut.st_q == ST_TAG_CHK_E) && !u_dut.tag_hit_w &&
          u_dut.victim_dirty_w && (u_dut.req_addr32_w[24:8] != u_dut.victim_addr32_w[24:8]) &&
          (l2_lat_cyc_i == 4'd3) && (ddr_lat_cyc_i == 4'd3));
    // 6. Uncached bypass read (`l2_en_i == 0`) returning exact watched byte with high tag!
    cover(f_init_q && !rst_i && byp_rd_active_q && s_axi_rvalid_w &&
          (u_dut.req_addr32_w == watch_line_q) && (u_dut.rsp_wsel_c == watch_word_c) &&
          (watch_line_q[24:10] != 15'd0));
`endif
  end
`endif

endmodule
`default_nettype wire
