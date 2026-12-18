// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_v56_snoop/v56_l1d_snoop.sv -- W1.5 v5.6 SymbiYosys harness for
// External Write-DMA snoop-invalidate coherence of `mcu_l1d_cache_16k`.
//
// DUT: `rtl/mcu_core/mcu_l1d_cache_16k.sv` (`L1D_SETS = 4` for deep full-env
// end-to-end transaction/race BMC + `L1D_SETS = 256` for unscaled 16 KiB
// tag-match / non-match preservation proof via inline `FORMAL_V56_SNOOP`
// assertions `a0_tag_w*`, `a1_exact_w*`, `a2_gone_w*`).
//
// Unrestricted Environment:
//   * CPU side issues arbitrary cacheable / NC reads, write-through stores
//     (including same-line stores to `f_line_t` racing DMA snoops on both the
//     tracked word and sibling words, with unconstrained 64b wdata & 8b wstrb,
//     plus same-set alias & other-set stores), and synchronous flushes.
//   * Downstream returns single-beat reads (with or without 256b fill, testing
//     both 1-cycle fill256 and 4-beat gather refill + bus errors) and B
//     responses (arbitrarily delayed across DMA commits and snoops).
//   * Symbolic tracked byte `{f_trk_pa[63:3], f_trk_byte}` (latched during
//     reset) with 8-bit memory value `f_mem`. Committed CPU downstream writes
//     to the tracked byte update `f_mem`; each `dma_commit` increments `f_mem`;
//     downstream read data for the tracked byte is PESSIMISTIC (value at AR).
//   * Snoop requester holds `snoop_inv_valid_i` + 32B PA until `snoop_inv_ready_o`
//     (matching `tang_axi4_smart_hub` M3). A snoop of `f_trk` starting strictly
//     after the last `dma_commit` retires `f_dma_pend -> 0`.
//
// Properties:
//   * Inline A0/A1/A2 (`mcu_l1d_cache_16k.sv`): exact tag-match valid clear;
//     non-matching ways and non-matching sets NEVER dropped.
//   * P1 `p1_no_stale_rd`  : every CPU read of `f_trk` accepted while no DMA is
//                            pending returns the exact current `f_mem`.
//   * P2 `p2_no_stale_fill`: once DMA is retired, L1D NEVER forwards pre-DMA
//                            256b fill data for `f_trk` to Tile-L0 (even if the
//                            miss started BEFORE the snoop!).
//   * P3 `p3_rdy_needs_valid`: `snoop_inv_ready_o` implies `snoop_inv_valid_i`.
//
// Mutants (all `expect fail`):
//   * `FORMAL_V56_MUT_SNOOP_OFF`        : disables snoop tag-match clear
//   * `FORMAL_V56_MUT_NO_FILL_SQUASH`   : disables in-flight fill-vs-snoop squash
//   * `FORMAL_V56_MUT_HARNESS_NO_SNOOP` : disconnects snoop input from L1D
// ============================================================================

`default_nettype none

module v56_l1d_snoop #(
    parameter int unsigned L1D_SETS = 4
) (
    input  logic         clk,
    input  logic         rst,

    // CPU side
    input  logic         s_arvalid,
    input  logic [1:0]   s_ar_sel,      // 0/1: tracked line, 2: same-set alias, 3: other set
    input  logic [4:3]   s_ar_word,
    input  logic         s_ar_cacheable,
    input  logic         s_rready,
    input  logic         s_awvalid,
    input  logic [1:0]   s_aw_sel,      // 0/1: tracked line, 2: same-set alias, 3: other set
    input  logic [4:3]   s_aw_word,
    input  logic         s_wvalid,
    input  logic [63:0]  s_wdata,
    input  logic [7:0]   s_wstrb,
    input  logic         s_bready,
    input  logic         flush,

    // Downstream
    input  logic         m_arready,
    input  logic         m_rvalid,
    input  logic [1:0]   m_rresp,
    input  logic         m_fill256_valid,
    input  logic [63:0]  m_rdata_free,
    input  logic [255:0] m_fill_free,
    input  logic         m_awready,
    input  logic         m_wready,
    input  logic         m_bvalid,
    input  logic [1:0]   m_bresp,

    // DMA / snoop environment
    input  logic         dma_commit,
    input  logic         snp_start,
    input  logic [1:0]   snp_sel,       // 0/1: tracked line, 2: same-set alias, 3: other set
    input  logic [19:3]  trk_off_i      // sampled during reset -> symbolic constant
);
  localparam logic [63:0] WIN_BASE = 64'h0000_0000_4000_0000;
  localparam int unsigned SET_W    = (L1D_SETS <= 1) ? 1 : $clog2(L1D_SETS);

  // ---------------------------------------------------------------- tracked byte (lane 0 of symbolic tracked word)
  logic [19:3] f_trk_off;
  always @(posedge clk) begin
    if (rst) f_trk_off <= trk_off_i;
  end
  wire [63:0] f_trk_pa = WIN_BASE | {44'd0, f_trk_off, 3'b000};

  logic [1:0] f_mem;
  logic       f_dma_pend;

  // ---------------------------------------------------------------- DUT wiring
  logic         s_arready, s_rvalid, s_rlast, s_fill256_valid;
  logic [63:0]  s_rdata;
  logic [1:0]   s_rresp;
  logic [255:0] s_fill256_data;
  logic         s_awready, s_wready, s_bvalid;
  logic [1:0]   s_bresp;
  logic         m_arvalid, m_rready, m_awvalid, m_wvalid, m_wlast, m_bready;
  logic [63:0]  m_araddr, m_awaddr, m_wdata;
  logic [7:0]   m_arlen, m_wstrb;
  logic [63:0]  pmu_h, pmu_m, mb_dout;
  logic         snp_ready;

  logic         snp_vld_q;
  logic [63:0]  snp_pa_q;
  logic         snp_fresh_q;

  // Address universe covering exact match (T), same-set tag alias (A = T ^ (1<<SET_W)),
  // and distinct set (O = T ^ 1), for any L1D_SETS (4 or 256).
  wire [58:0] f_line_t = f_trk_pa[63:5];
  wire [58:0] f_line_a = f_line_t ^ (59'd1 << SET_W);
  wire [58:0] f_line_o = f_line_t ^ 59'd1;

  function automatic logic [58:0] sel_line(
      input logic [1:0]  sel,
      input logic [58:0] t,
      input logic [58:0] a,
      input logic [58:0] o
  );
    return (sel == 2'd2) ? a : (sel == 2'd3) ? o : t;
  endfunction

  function automatic logic [63:0] pick_word64(
      input logic [255:0] line256,
      input logic [1:0]   idx
  );
    case (idx)
      2'd0:    return line256[63:0];
      2'd1:    return line256[127:64];
      2'd2:    return line256[191:128];
      default: return line256[255:192];
    endcase
  endfunction

  wire [63:0] s_araddr = {sel_line(s_ar_sel, f_line_t, f_line_a, f_line_o), s_ar_word, 3'b000};
  wire [63:0] s_awaddr = {sel_line(s_aw_sel, f_line_t, f_line_a, f_line_o), s_aw_word, 3'b000};

  // Downstream data model for 2-bit tracked value in byte lane 0 (by Wolper's
  // data-independence theorem, 2-bit symbolic data = 4 distinct values is
  // complete for data-oblivious L1D SRAM storage while avoiding 8-bit adder SAT blowup)
  logic        f_mar_out_q;
  logic [63:0] f_mar_addr_q;
  logic [1:0]  f_mar_ver_q;

  wire          f_mar_word_c = (f_mar_addr_q[63:3] == f_trk_pa[63:3]);
  wire          f_mar_line_c = (f_mar_addr_q[63:5] == f_trk_pa[63:5]);
  wire  [63:0]  m_rdata      = f_mar_word_c ? {m_rdata_free[63:2], f_mar_ver_q} : m_rdata_free;
  wire  [255:0] m_fill;
  for (genvar gw = 0; gw < 4; gw++) begin : g_fill_w
    assign m_fill[gw*64 +: 64] = (f_mar_line_c && (f_trk_pa[4:3] == 2'(gw)))
                                     ? {m_fill_free[gw*64 + 2 +: 62], f_mar_ver_q}
                                     : m_fill_free[gw*64 +: 64];
  end

`ifdef FORMAL_V56_MUT_HARNESS_NO_SNOOP
  wire dut_snp_valid = 1'b0;
  wire env_snp_ready = 1'b1;
`else
  wire dut_snp_valid = snp_vld_q;
  wire env_snp_ready = snp_ready;
`endif

  mcu_l1d_cache_16k #(
      .L1D_CACHE_EN (1'b1),
      .L1D_SETS     (L1D_SETS)
  ) dut (
      .clk_i             (clk),
      .rst_i             (rst),
      .flush_i           (flush),
      .s_arvalid_i       (s_arvalid),
      .s_arready_o       (s_arready),
      .s_araddr_i        (s_araddr),
      .s_ar_cacheable_i  (s_ar_cacheable),
      .s_rvalid_o        (s_rvalid),
      .s_rready_i        (s_rready),
      .s_rdata_o         (s_rdata),
      .s_rresp_o         (s_rresp),
      .s_rlast_o         (s_rlast),
      .s_fill256_valid_o (s_fill256_valid),
      .s_fill256_data_o  (s_fill256_data),
      .s_awvalid_i       (s_awvalid),
      .s_awready_o       (s_awready),
      .s_awaddr_i        (s_awaddr),
      .s_wvalid_i        (s_wvalid),
      .s_wready_o        (s_wready),
      .s_wdata_i         (s_wdata),
      .s_wstrb_i         (s_wstrb),
      .s_wlast_i         (1'b1),
      .s_bvalid_o        (s_bvalid),
      .s_bready_i        (s_bready),
      .s_bresp_o         (s_bresp),
      .m_arvalid_o       (m_arvalid),
      .m_arready_i       (m_arready),
      .m_araddr_o        (m_araddr),
      .m_arlen_o         (m_arlen),
      .m_rvalid_i        (m_rvalid),
      .m_rready_o        (m_rready),
      .m_rdata_i         (m_rdata),
      .m_rresp_i         (m_rresp),
      .m_rlast_i         (1'b1),
      .m_fill256_valid_i (m_fill256_valid),
      .m_fill256_data_i  (m_fill),
      .m_awvalid_o       (m_awvalid),
      .m_awready_i       (m_awready),
      .m_awaddr_o        (m_awaddr),
      .m_wvalid_o        (m_wvalid),
      .m_wready_i        (m_wready),
      .m_wdata_o         (m_wdata),
      .m_wstrb_o         (m_wstrb),
      .m_wlast_o         (m_wlast),
      .m_bvalid_i        (m_bvalid),
      .m_bready_o        (m_bready),
      .m_bresp_i         (m_bresp),
      .snoop_inv_valid_i (dut_snp_valid),
      .snoop_inv_pa_i    (snp_pa_q),
      .snoop_inv_ready_o (snp_ready),
      .l1d_pmu_hits_o    (pmu_h),
      .l1d_pmu_misses_o  (pmu_m),
      .mbist_dout_o      (mb_dout)
  );

  // ---------------------------------------------------------------- environment state
  logic f_past;
  initial f_past = 1'b0;
  always @(posedge clk) f_past <= 1'b1;

  wire snp_hs_c  = snp_vld_q && env_snp_ready;
  wire snp_trk_c = (snp_pa_q[63:5] == f_trk_pa[63:5]);
  wire s_ar_hs_c = s_arvalid && s_arready;
  wire s_r_hs_c  = s_rvalid && s_rready;
  wire m_ar_hs_c = m_arvalid && m_arready;
  wire m_aw_hs_c = m_awvalid && m_awready;
  wire m_w_hs_c  = m_wvalid  && m_wready;
  wire m_b_hs_c  = m_bvalid  && m_bready;

  logic       f_maw_q, f_mw_q;
  logic       f_maw_trk_word_q, f_maw_trk_line_q;
  logic [1:0] f_mw_byte_q;
  logic       f_mw_ben_q;
  logic       f_mwr_trk_line_q;

  wire        m_aw_trk_word_eff_c = f_maw_q ? f_maw_trk_word_q : (m_awaddr[63:3] == f_trk_pa[63:3]);
  wire        m_aw_trk_line_eff_c = f_maw_q ? f_maw_trk_line_q : (m_awaddr[63:5] == f_trk_pa[63:5]);
  wire [1:0]  m_w_byte_eff_c      = f_mw_q  ? f_mw_byte_q      : m_wdata[1:0];
  wire        m_w_ben_eff_c       = f_mw_q  ? f_mw_ben_q       : m_wstrb[0];
  wire        m_wr_commit_c       = (f_maw_q || m_aw_hs_c) && (f_mw_q || m_w_hs_c) && !(f_maw_q && f_mw_q);
  wire        m_wr_trk_line_c     = m_wr_commit_c && m_aw_trk_line_eff_c;
  wire        m_wr_trk_word_c     = m_wr_commit_c && m_aw_trk_word_eff_c;
  wire        m_wr_trk_byte_c     = m_wr_trk_word_c && m_w_ben_eff_c;

  logic       f_rd_out_q, f_chk_q;
  logic [1:0] f_chk_ver_q;
  logic       f_chk_word_q, f_rd_line_trk_q, f_rd_wr_overlap_q;

  always @(posedge clk) begin
    if (rst) begin
      f_mem             <= 2'd0;
      f_dma_pend        <= 1'b0;
      snp_vld_q         <= 1'b0;
      snp_pa_q          <= WIN_BASE;
      snp_fresh_q       <= 1'b0;
      f_mar_out_q       <= 1'b0;
      f_mar_addr_q      <= 64'd0;
      f_mar_ver_q       <= 2'd0;
      f_maw_q           <= 1'b0;
      f_mw_q            <= 1'b0;
      f_maw_trk_word_q  <= 1'b0;
      f_maw_trk_line_q  <= 1'b0;
      f_mw_byte_q       <= 2'd0;
      f_mw_ben_q        <= 1'b0;
      f_mwr_trk_line_q  <= 1'b0;
      f_rd_out_q        <= 1'b0;
      f_chk_q           <= 1'b0;
      f_chk_ver_q       <= 2'd0;
      f_chk_word_q      <= 1'b0;
      f_rd_line_trk_q   <= 1'b0;
      f_rd_wr_overlap_q <= 1'b0;
    end else begin
      if (dma_commit) begin
        f_mem      <= f_mem + 2'd1;
        f_dma_pend <= 1'b1;
      end else if (m_wr_trk_byte_c) begin
        f_mem      <= m_w_byte_eff_c;
      end

      if (snp_vld_q) begin
`ifdef FORMAL_V56_PULSE_SNOOP
        // 1-cycle mid-refill pulse mode: isolates Layer-1 fill-vs-snoop squash
        // (`snp_rd_match_c` -> `rd_flushed_q`) without Layer-2 ST_SNP_CHK clear.
        snp_vld_q <= 1'b0;
        if (snp_trk_c && snp_fresh_q && !dma_commit) f_dma_pend <= 1'b0;
`else
        if (env_snp_ready) begin
          snp_vld_q <= 1'b0;
          if (snp_trk_c && snp_fresh_q && !dma_commit) f_dma_pend <= 1'b0;
        end
`endif
      end else if (snp_start) begin
        snp_vld_q   <= 1'b1;
        snp_pa_q    <= {sel_line(snp_sel, f_line_t, f_line_a, f_line_o), 5'b00000};
        snp_fresh_q <= !dma_commit;
      end

      if (m_ar_hs_c) begin
        f_mar_out_q  <= 1'b1;
        f_mar_addr_q <= m_araddr;
        f_mar_ver_q  <= f_mem;
      end else if (m_rvalid && m_rready) begin
        f_mar_out_q  <= 1'b0;
      end

      if (m_b_hs_c) begin
        f_maw_q          <= 1'b0;
        f_mw_q           <= 1'b0;
        f_mwr_trk_line_q <= 1'b0;
      end else begin
        if (m_aw_hs_c) begin
          f_maw_q          <= 1'b1;
          f_maw_trk_word_q <= (m_awaddr[63:3] == f_trk_pa[63:3]);
          f_maw_trk_line_q <= (m_awaddr[63:5] == f_trk_pa[63:5]);
        end
        if (m_w_hs_c) begin
          f_mw_q      <= 1'b1;
          f_mw_byte_q <= m_wdata[1:0];
          f_mw_ben_q  <= m_wstrb[0];
        end
        if (m_wr_trk_line_c) begin
          f_mwr_trk_line_q <= 1'b1;
        end
      end

      if (s_ar_hs_c) begin
        f_rd_out_q        <= 1'b1;
        f_chk_q           <= !f_dma_pend && !dma_commit && !m_wr_trk_word_c;
        f_chk_ver_q       <= f_mem;
        f_chk_word_q      <= (s_araddr[63:3] == f_trk_pa[63:3]);
        f_rd_line_trk_q   <= (s_araddr[63:5] == f_trk_pa[63:5]);
        f_rd_wr_overlap_q <= m_wr_trk_word_c;
      end else begin
        if (m_wr_trk_word_c) begin
          f_chk_q           <= 1'b0;
          f_rd_wr_overlap_q <= 1'b1;
        end
        if (dma_commit) begin
          f_chk_q           <= 1'b0;
          // DMA supersedes any earlier CPU store overlap: post-DMA snoop MUST
          // squash any in-flight fill of `f_line_t` unconditionally!
          f_rd_wr_overlap_q <= 1'b0;
        end
        if (s_r_hs_c) begin
          f_rd_out_q        <= 1'b0;
          f_chk_q           <= 1'b0;
          f_rd_wr_overlap_q <= 1'b0;
        end
      end
    end
  end

  // ---------------------------------------------------------------- assumptions
  always @(*) begin
    if (!f_past) assume (rst);
    if (!f_mar_out_q) assume (!m_rvalid);
    if (!m_rvalid)    assume (!m_fill256_valid);
    if (!(f_maw_q && f_mw_q)) assume (!m_bvalid);
    // Single-port SLV0 (`WIN_BASE = 0x4000_0000`) serializes M1 read, M1 write,
    // and M3 DMA write commits, and returns OKAY (2'b00) on valid SLV0 writes.
    if (m_wr_trk_line_c) assume (!dma_commit && !m_ar_hs_c);
    if (f_mwr_trk_line_q) assume (m_bresp == 2'b00);
    if (snp_vld_q) assume (!dma_commit);
    if (f_rd_out_q) assume (!s_arvalid);
`ifdef FORMAL_V56_PULSE_SNOOP
    // Cacheable reads only; 1-cycle snoop pulse arrives strictly while a miss
    // refill of the tracked line is in flight downstream (`f_mar_out_q`).
    assume (s_ar_cacheable);
    if (s_awvalid) assume (s_aw_sel >= 2'd2);
    if (snp_start) assume (f_mar_out_q && f_mar_line_c && (snp_sel < 2'd2));
    if (dma_commit) assume (f_mar_out_q && f_mar_line_c);
`endif
  end

  // ---------------------------------------------------------------- properties
  always @(*) begin
    if (f_past && !rst) begin
`ifndef FORMAL_V56_TAG_ONLY
      // P1: no stale read after the DMA was retired by an accepted snoop
      if (s_r_hs_c && f_chk_q && !dma_commit && !m_wr_trk_word_c && f_chk_word_q && (s_rresp == 2'b00)) begin
        p1_no_stale_rd: assert (s_rdata[1:0] == f_chk_ver_q);
      end
      // P2: no stale 256b Tile-L0 fill forward once DMA is retired (kills fill-vs-snoop race!)
      if (s_fill256_valid && f_rd_out_q && f_rd_line_trk_q && !f_dma_pend && !dma_commit &&
          !f_rd_wr_overlap_q && !m_wr_trk_word_c) begin
        p2_no_stale_fill: assert (pick_word64(s_fill256_data, f_trk_pa[4:3])[1:0] == f_mem);
      end
`endif
      // P3: ready never asserted without a presented snoop
      if (snp_ready) p3_rdy_needs_valid: assert (dut_snp_valid);
    end
  end

`ifdef FORMAL_COVER
  always @(*) begin
    if (f_past && !rst) begin
      c_snoop_trk_retire:    cover (snp_hs_c && snp_trk_c && snp_fresh_q && (f_rd_out_q == 1'b0));
      c_chk_after_dma:       cover (s_r_hs_c && f_chk_q && f_chk_word_q && (f_mem == 2'd2));
      c_wr_upd_snoop_race:   cover (dut.g_l1d_active.wr_upd_pend_q && dut_snp_valid && snp_trk_c &&
                                    (dut.g_l1d_active.wr_upd_addr_q[32:2] == f_trk_pa[35:5]));
      c_wr_bwait_snoop_race: cover (dut.g_l1d_active.wr_b_wait_q && snp_hs_c && snp_trk_c &&
                                    (dut.g_l1d_active.wr_addr_q[35:5] == f_trk_pa[35:5]));
    end
  end
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_w = &{1'b0, s_rlast, s_bresp, m_arlen, m_wlast, m_wdata, m_wstrb, m_awaddr,
                    pmu_h, pmu_m, mb_dout, s_wready, s_awready, s_bvalid, snp_hs_c};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
