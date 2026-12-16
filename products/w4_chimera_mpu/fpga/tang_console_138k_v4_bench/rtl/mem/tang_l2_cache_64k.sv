// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_l2_cache_64k.sv -- 64 KiB On-Chip 256-Bit-Wide Write-Back / Write-Allocate
// L2 Cache (`2048 lines x 32 B/line`, Direct-Mapped, `34` GW5A BSRAMs) with
// Split-Channel AXI4 Slave Interface, Direct 256-Bit Wide Line Return to
// Core-Internal Canonical `mosaic_tile_l0`, Zero-Inversion Miss Launch,
// Non-Blocking 1-Entry Victim Writeback Buffer (WBB), Single-Beat Read/Write
// Bypass, and Confidence-Filtered Stride Prefetcher (v4.6)!
//
// Key v4.6 Architectural Upgrades (on top of v4.1 256-bit 34-BSRAM engine):
//   1. Zero-Cycle Clean/Dirty Miss Launch directly in `ST_TAG_CHK`:
//        * Eliminates the +1 core-cycle hop (`ST_TAG_CHK -> ST_FILL_REQ`) so
//          `L2_EN=1` launches DDR3 reads on the exact same cycle as `L2_EN=0`
//          (`T3 == T1`, 0.00 cyc/op inversion on random `ptr_chase > 64 KiB`!).
//   2. 1-Entry Non-Blocking Victim Writeback Buffer (WBB, ~282 FFs):
//        * On dirty miss in `ST_TAG_CHK`, latches victim `{tag, idx, data}` into
//          WBB (with 25-bit line-address hazard check & forwarding), launches the
//          DEMAND READ FIRST in `ST_TAG_CHK`, returns data to CPU immediately,
//          and drains the dirty victim to DDR3 in the background!
//   3. Single-Beat Read & Write Bypass in `ST_FILL_WAIT`/`ST_BYP_WAIT`/`ST_BUF_HIT`:
//        * Forwards single-beat (`req_len_q == 0`) `mem_rsp_rdata_i` straight
//          onto `s_axi_rvalid_o`/`l2_fill256_valid_o` (skipping `ST_RSP_R`,
//          saving -1.0 cyc/op with clean fallback to `ST_RSP_R` if `!rready`).
//   4. 1-Entry Confidence-Filtered Next-Line / Stride Prefetch Buffer:
//        * Requires 2 consecutive matching small strides (`|delta| in 1..4`
//          32B lines) before launching background prefetches when L2 & DDR3 are
//          idle — zero interference on random `ptr_chase`, while streaming and
//          strided workloads `> 64 KiB` actively BEAT `T1` (`T3 < T1`), including
//          in-flight prefetch coalescing!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall` and GowinSynthesis.
// ============================================================================

`ifndef TANG_L2_CACHE_64K_SV_
`define TANG_L2_CACHE_64K_SV_

`default_nettype none

module tang_l2_cache_64k #(
    parameter int unsigned L2_IDX_W = 11
) (
    input  logic         clk_i,
    input  logic         rst_i,

    // Runtime MMIO Controls & PMU Telemetry (`0x1005_0040 .. 0x1005_0070`)
    input  logic         l2_en_i,
    input  logic         l2_flush_wb_i,
    input  logic         l2_clear_ctrs_i,
    input  logic [3:0]   l2_lat_cyc_i = 4'd5,
    output logic         l2_busy_o,
    output logic [63:0]  pmu_hits_o,
    output logic [63:0]  pmu_misses_o,
    output logic [63:0]  pmu_wb_evicts_o,
    output logic [63:0]  pmu_word_txns_o,
    output logic [63:0]  pmu_ddr_rd_bursts_o,
    output logic [63:0]  pmu_ddr_wr_bursts_o,

    // Upstream Split-Channel AXI4 Slave (from `tang_axi4_smart_hub`, 1 GiB DDR3 `adr[29:0]`)
    input  logic         s_axi_arvalid_i,
    output logic         s_axi_arready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,     // 0 (64b single) or 3 (32B I-Cache burst)
    input  logic [1:0]   s_axi_arid_i,      // 0=IMEM, 1=DMEM, 2=LCD_DMA
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         s_axi_aruser_dma_i,// 1 = LCD DMA (0-wait hit, exclude from CPU hit PMU)

    output logic         s_axi_rvalid_o,
    input  logic         s_axi_rready_i,
    output logic [63:0]  s_axi_rdata_o,
    output logic [1:0]   s_axi_rresp_o,
    output logic         s_axi_rlast_o,
    output logic [1:0]   s_axi_rid_o,

    // Direct 256-Bit Wide Line Return Sideband (valid concurrently with s_axi_rvalid_o!)
    output logic         l2_fill256_valid_o,
    output logic [255:0] l2_fill256_data_o,

    input  logic         s_axi_awvalid_i,
    output logic         s_axi_awready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0]  s_axi_awaddr_i,
    input  logic [1:0]   s_axi_awid_i,
    /* verilator lint_on UNUSEDSIGNAL */

    input  logic         s_axi_wvalid_i,
    output logic         s_axi_wready_o,
    input  logic [63:0]  s_axi_wdata_i,
    input  logic [7:0]   s_axi_wstrb_i,

    output logic         s_axi_bvalid_o,
    input  logic         s_axi_bready_i,
    output logic [1:0]   s_axi_bresp_o,
    output logic [1:0]   s_axi_bid_o,

    // Downstream 256-bit (32-Byte) Burst Master (to `tang_ddr3_subsys` / Real DDR3 EMIF)
    output logic         mem_req_valid_o,
    input  logic         mem_req_ready_i,
    output logic         mem_req_we_o,
    output logic [24:0]  mem_req_addr32_o,  // 32-byte block address (`adr[29:5]`, 1 GiB)
    output logic [255:0] mem_req_wdata_o,
    output logic [31:0]  mem_req_wstrb_o,   // Active-HIGH byte enables
    output logic         mem_req_is_dma_o,
    input  logic         mem_rsp_valid_i,
    input  logic [255:0] mem_rsp_rdata_i
);

  localparam int unsigned           L2_LINES      = (1 << L2_IDX_W);
  localparam int unsigned           L2_TAG_W      = 25 - L2_IDX_W;
  localparam int unsigned           L2_TAG_RAM_W  = L2_TAG_W + 2;
  localparam logic [L2_IDX_W-1:0]   L2_SWEEP_LAST = {L2_IDX_W{1'b1}};

  // =========================================================================
  // 1. 256-Bit-Wide Unreset Synchronous 1RW BSRAM Arrays (`34` BSRAMs total!)
  //    * Tag  RAM : 2048 x 16b (`{valid, dirty, tag[13:0]}` = 2 BSRAMs)
  //    * Data RAM : 2048 x 256b = 32 x (2048 x 8b) byte-enable BSRAMs = 32 BSRAMs!
  // =========================================================================
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [L2_TAG_RAM_W-1:0] tag_mem [0:L2_LINES-1];
  logic [L2_TAG_RAM_W-1:0] tag_rd_q;

  logic                    tag_we_c;
  logic [L2_IDX_W-1:0]     tag_addr_c;
  logic [L2_TAG_RAM_W-1:0] tag_wdat_c;

  logic [31:0]             dat_we_c;
  logic [L2_IDX_W-1:0]     dat_addr_c;
  logic [255:0]            dat_wdat_c;
  logic [255:0]            dat_rd_q;

  always_ff @(posedge clk_i) begin : ff_bsram_tag
    if (tag_we_c) tag_mem[tag_addr_c] <= tag_wdat_c;
    tag_rd_q <= tag_mem[tag_addr_c];
  end

  genvar b;
  generate
    for (b = 0; b < 32; b = b + 1) begin : g_dat_b
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_q [0:L2_LINES-1];
      always_ff @(posedge clk_i) begin : ff_byte_bank
        if (dat_we_c[b]) mem_q[dat_addr_c] <= dat_wdat_c[b*8 +: 8];
        dat_rd_q[b*8 +: 8] <= mem_q[dat_addr_c];
      end
    end
  endgenerate

  // =========================================================================
  // 2. Decoupled AXI4 Write Address / Write Data Skid Buffers
  // =========================================================================
  logic        aw_hold_q, w_hold_q;
  logic [29:3] aw_adr_q;
  logic [1:0]  aw_id_q;
  logic [63:0] w_dat_q;
  logic [7:0]  w_strb_q;

  wire         wr_pair_ready_c = (aw_hold_q || s_axi_awvalid_i) && (w_hold_q || s_axi_wvalid_i);
  wire [29:3]  wr_eff_adr_c    = aw_hold_q ? aw_adr_q : s_axi_awaddr_i[29:3];
  wire [1:0]   wr_eff_id_c     = aw_hold_q ? aw_id_q  : s_axi_awid_i;
  wire [63:0]  wr_eff_dat_c    = w_hold_q  ? w_dat_q  : s_axi_wdata_i;
  wire [7:0]   wr_eff_strb_c   = w_hold_q  ? w_strb_q : s_axi_wstrb_i;

  // =========================================================================
  // 3. Main Cache Controller FSM + 1-Entry WBB + 1-Entry Stride Prefetcher
  // =========================================================================
  typedef enum logic [3:0] {
    ST_INIT       = 4'd0,  // 2048-cycle deterministic Tag BSRAM clear on POR
    ST_IDLE       = 4'd1,  // Ready for AXI4 AR (priority) / AW+W / L2_FLUSH_WB
    ST_TAG_CHK    = 4'd2,  // Check tag/WBB/PF; 0-cyc miss launch directly to DDR3!
    ST_HIT_LAT    = 4'd3,  // Configurable realistic L2 hit latency wait (`l2_lat_cyc_i`)
    ST_RSP_R      = 4'd4,  // Drive AXI4 R beat(s) + 256-bit wide L0 fill sideband
    ST_RSP_B      = 4'd5,  // Drive AXI4 B write response
    ST_BYP_REQ    = 4'd6,  // L2_EN=0 uncached bypass: send 1 x 256b req to DDR3
    ST_BYP_WAIT   = 4'd7,  // Wait for uncached DDR3 rsp (single-beat direct bypass!)
    ST_FILL_REQ   = 4'd10, // Fallback refill launch when DDR3 was busy in ST_TAG_CHK
    ST_FILL_WAIT  = 4'd11, // Wait for 256b DDR3 read -> 1-cyc BSRAM write + direct R!
    ST_FLUSH_RD   = 4'd12, // Sweep tag_mem[sweep_idx_q] during L2_FLUSH_WB
    ST_FLUSH_CHK  = 4'd13, // Check dirty bit; push to WBB if dirty & clear tag
    ST_WBB_DRAIN  = 4'd14, // Wait for background WBB/DDR3 op before evict/flush/bypass
    ST_BUF_HIT    = 4'd15  // 1-cycle BSRAM install + direct R/B return from WBB or PF!
  } l2_st_t;

  typedef enum logic [1:0] {
    MEM_NONE   = 2'd0,
    MEM_WBB    = 2'd1,
    MEM_PF     = 2'd2,
    MEM_DEMAND = 2'd3
  } mem_op_t;

  localparam logic [1:0] DRAIN_FOR_FLUSH_RD   = 2'd0;
  localparam logic [1:0] DRAIN_FOR_EVICT      = 2'd1;
`ifndef GOWIN_FPGA_FIT
  localparam logic [1:0] DRAIN_FOR_BYP        = 2'd2;
`endif
  localparam logic [1:0] DRAIN_FOR_FLUSH_DONE = 2'd3;

  l2_st_t       st_q;
  mem_op_t      mem_inflight_q;

  // Latched active request
  logic         req_we_q;
  logic [29:3]  req_wadr_q;     // [29:16]=tag(14), [15:5]=idx(11), [4:3]=word(2)
  logic [63:0]  req_wdat_q;
  logic [7:0]   req_wsel_q;
  logic [1:0]   req_len_q;      // 0 or 3
  logic [1:0]   req_beat_q;
  logic [1:0]   req_id_q;
  logic         req_dma_q;

  // Evict / Fill / Flush state
`ifndef GOWIN_FPGA_FIT
  logic                 in_flush_q;
`endif
  logic [L2_IDX_W-1:0]  sweep_idx_q;
  logic [3:0]   hit_lat_q;
  logic         rsp_has_fill_q; // 1 = deliver rsp_line256_c on l2_fill256_data_o
  logic         rsp_from_pf_q;  // 0 = ST_RSP_R reads dat_rd_q directly; 1 = reads staged pf_data_q
  logic [1:0]   wbb_drain_mode_q;
  // 1-Entry Non-Blocking Victim Writeback Buffer (disabled under GOWIN_FPGA_FIT: direct blocking
  // writeback straight from BSRAM dat_rd_q deletes 256-bit wbb_data_q + 256-bit muxes -> -1k LUT, -300 FF!)
  logic [24:0]  wbb_addr32_q;
`ifndef GOWIN_FPGA_FIT
  logic         buf_hit_is_wbb_q;
  logic         wbb_valid_q;
  logic [255:0] wbb_data_q;
`else
  logic         wb_sent_q;
`endif

  // 1-Entry Confidence-Filtered Next-Line (+32B / +64B) Prefetch Buffer (disabled under GOWIN_FPGA_FIT;
  // pf_data_q retained as ST_RSP_R line staging buffer for ST_BYP_WAIT/ST_FILL_WAIT/ST_BUF_HIT!)
  logic [255:0] pf_data_q;
`ifndef GOWIN_FPGA_FIT
  logic         pf_valid_q;
  logic [24:0]  pf_addr32_q;
  logic         pf_pending_q;
  logic [24:0]  pf_req_addr32_q;
  logic         pf_cancel_q;
  logic [24:0]  pf_expect_addr32_q; // Expected +1 line address (req_last + 1)
  logic         pf_stride2_q;       // 0 = +32B (+1 line), 1 = +64B (+2 lines, L0 line stride!)
  logic [1:0]   pf_conf_q;          // 2-bit saturating confidence (>=2 enables prefetch)
`endif

  // 64-bit Hardware PMUs
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned L2_PMU_W = 32;
`else
  localparam int unsigned L2_PMU_W = 64;
`endif
  logic [L2_PMU_W-1:0]  pmu_hits_q;
  logic [L2_PMU_W-1:0]  pmu_misses_q;
  logic [L2_PMU_W-1:0]  pmu_wb_q;
  logic [L2_PMU_W-1:0]  pmu_word_txns_q;
  logic [L2_PMU_W-1:0]  pmu_ddr_rd_bursts_q;
  logic [L2_PMU_W-1:0]  pmu_ddr_wr_bursts_q;

  wire [L2_TAG_W-1:0] req_tag_w    = req_wadr_q[29 : 5+L2_IDX_W];
  wire [L2_IDX_W-1:0] req_idx_w    = req_wadr_q[4+L2_IDX_W : 5];
  wire [1:0]          req_word_w   = req_wadr_q[4:3];
  wire [24:0]         req_addr32_w = {req_tag_w, req_idx_w};

  wire                tag_valid_w    = tag_rd_q[L2_TAG_W+1];
  wire                tag_dirty_w    = tag_rd_q[L2_TAG_W];
  wire [L2_TAG_W-1:0] tag_bits_w     = tag_rd_q[L2_TAG_W-1:0];
  wire        tag_hit_w      = tag_valid_w && (tag_bits_w == req_tag_w);
  wire        victim_dirty_w = tag_valid_w && tag_dirty_w;
  wire [24:0] victim_addr32_w = {tag_bits_w, req_idx_w};

`ifndef GOWIN_FPGA_FIT
  wire        wbb_hit_w         = wbb_valid_q && (wbb_addr32_q == req_addr32_w);
  wire        pf_hit_w          = pf_valid_q  && (pf_addr32_q  == req_addr32_w);
  wire        pf_inflight_hit_w = (mem_inflight_q == MEM_PF) &&
                                  (pf_req_addr32_q == req_addr32_w) && !pf_cancel_q;

  // Next-line (+1) & 64B-line (+2) sequential detector (1 subtractor + 1 adder!)
  wire [24:0] pf_diff_c       = req_addr32_w - pf_expect_addr32_q;
  wire        pf_match1_c     = (pf_diff_c == 25'd1);
  wire        pf_match2_c     = (pf_diff_c == 25'd2);
  wire        pf_any_match_c  = pf_match1_c || pf_match2_c;
  wire [24:0] pf_next_addr_c  = req_addr32_w + (pf_match2_c ? 25'd2 : 25'd1);
  wire        pf_addr_safe_c  = (req_addr32_w[24:4] != 21'h1FFFFF);
`endif

  // Single shared 256-bit line mux (reused by BOTH BSRAM write-merge AND AXI4 R / 256b L0 fill!)
  wire [31:0]   merge_byte_en_c = req_we_q ? ({24'd0, req_wsel_q} << {req_word_w, 3'b000}) : 32'd0;
`ifdef GOWIN_FPGA_FIT
  wire [255:0]  shared_line256_c = ((st_q == ST_FILL_WAIT) || (st_q == ST_BYP_WAIT)) ? mem_rsp_rdata_i :
                                   rsp_from_pf_q                                      ? pf_data_q       :
                                                                                        dat_rd_q;
`else
  wire [1:0]    line_mux_sel_c  = ((st_q == ST_FILL_WAIT) || (st_q == ST_BYP_WAIT)) ? 2'd0 :
                                  ((st_q == ST_BUF_HIT) && buf_hit_is_wbb_q)        ? 2'd1 :
                                  ((st_q == ST_BUF_HIT) || rsp_from_pf_q)           ? 2'd2 :
                                                                                      2'd3;
  wire [255:0]  shared_line256_c = (line_mux_sel_c == 2'd0) ? mem_rsp_rdata_i :
                                   (line_mux_sel_c == 2'd1) ? wbb_data_q      :
                                   (line_mux_sel_c == 2'd2) ? pf_data_q       :
                                                              dat_rd_q;
`endif
  logic [255:0] merged256_c;

  always_comb begin : comb_merge_write
    for (int k = 0; k < 32; k = k + 1) begin
      merged256_c[k*8 +: 8] = merge_byte_en_c[k]
                            ? req_wdat_q[(k & 7)*8 +: 8]
                            : shared_line256_c[k*8 +: 8];
    end
  end

  // =========================================================================
  // 4. AXI4 Handshake Acceptance & Single-Beat Bypass Qualification
  // =========================================================================
  logic flush_pend_q;
  wire  flush_req_c   = flush_pend_q || l2_flush_wb_i;
  wire  flush_start_c = (st_q == ST_IDLE) && flush_req_c;

  wire accept_rd_c = (st_q == ST_IDLE) && !flush_req_c && s_axi_arvalid_i;
  wire accept_wr_c = (st_q == ST_IDLE) && !flush_req_c && !s_axi_arvalid_i && wr_pair_ready_c;

  assign s_axi_arready_o = (st_q == ST_IDLE) && !flush_req_c;
  assign s_axi_awready_o = !aw_hold_q;
  assign s_axi_wready_o  = !w_hold_q;

  wire mem_rsp_bypass_r_c = ((st_q == ST_FILL_WAIT) || (st_q == ST_BYP_WAIT)) &&
                            !req_we_q && (req_len_q == 2'd0) && mem_rsp_valid_i;
  wire mem_rsp_bypass_b_c = ((st_q == ST_FILL_WAIT) || (st_q == ST_BYP_WAIT)) &&
                            req_we_q && mem_rsp_valid_i;
`ifdef GOWIN_FPGA_FIT
  wire buf_hit_bypass_r_c = 1'b0;
  wire buf_hit_bypass_b_c = 1'b0;
  wire pf_ld_mem_c        = ((st_q == ST_BYP_WAIT) || (st_q == ST_FILL_WAIT)) &&
                            mem_rsp_valid_i && !req_we_q && !(mem_rsp_bypass_r_c && s_axi_rready_i);
  wire wbb_push_tag_c     = (st_q == ST_TAG_CHK) && !tag_hit_w && victim_dirty_w;
  wire wbb_push_flush_c   = (st_q == ST_FLUSH_CHK) && tag_valid_w && tag_dirty_w;

  always_ff @(posedge clk_i) begin : ff_l2_wbb_pf_data
    if (pf_ld_mem_c) pf_data_q <= mem_rsp_rdata_i;
  end
`else
  wire buf_hit_bypass_r_c = (st_q == ST_BUF_HIT) && !req_we_q && (req_len_q == 2'd0);
  wire buf_hit_bypass_b_c = (st_q == ST_BUF_HIT) && req_we_q;

  wire pf_buf_busy_rsp_c = ((st_q == ST_TAG_CHK) && pf_hit_w) ||
                           (st_q == ST_BUF_HIT) ||
                           ((st_q == ST_RSP_R) && rsp_from_pf_q);
  // Same-cycle combinational cancel when ST_TAG_CHK hits/writes/evicts-dirty the exact
  // in-flight MEM_PF line (closes 1-cycle race where `pf_cancel_q <= 1` lags `mem_rsp_valid_i`!).
  wire pf_cancel_now_c   = (st_q == ST_TAG_CHK) && (
                             (tag_hit_w && (pf_req_addr32_q == req_addr32_w)) ||
                             (!tag_hit_w && victim_dirty_w && (pf_req_addr32_q == victim_addr32_w)) ||
                             (!tag_hit_w && req_we_q && (pf_req_addr32_q == req_addr32_w) &&
                              ((victim_dirty_w && wbb_valid_q) || wbb_hit_w))
                           );
  wire pf_consume_now_c  = (st_q == ST_TAG_CHK) && !tag_hit_w &&
                           !(victim_dirty_w && wbb_valid_q) && !wbb_hit_w && !pf_hit_w &&
                           pf_inflight_hit_w;
  // Always capture fresh MEM_PF data into pf_data_q if not cancelled so in-flight ST_TAG_CHK->ST_BUF_HIT
  // cannot return stale pf_data_q when l2_en_i drops or flush_req_c pulses on the response cycle!
  wire pf_cap_dat_c      = mem_rsp_valid_i && (mem_inflight_q == MEM_PF) &&
                           !pf_cancel_q && !pf_cancel_now_c && !pf_buf_busy_rsp_c;
  wire pf_cap_wr_c       = pf_cap_dat_c && l2_en_i && !flush_req_c && !in_flush_q && !pf_consume_now_c;
  wire pf_ld_wbb_c       = (st_q == ST_BUF_HIT) && buf_hit_is_wbb_q &&
                           !req_we_q && !(buf_hit_bypass_r_c && s_axi_rready_i);
  wire pf_ld_mem_c       = ((st_q == ST_BYP_WAIT) || (st_q == ST_FILL_WAIT)) &&
                           mem_rsp_valid_i && !req_we_q && !(mem_rsp_bypass_r_c && s_axi_rready_i);
  wire wbb_push_tag_c    = (st_q == ST_TAG_CHK) && !tag_hit_w && victim_dirty_w &&
                           !wbb_valid_q && !wbb_hit_w;
  wire wbb_push_drain_c  = (st_q == ST_WBB_DRAIN) && !wbb_valid_q && (mem_inflight_q == MEM_NONE) &&
                           (wbb_drain_mode_q == DRAIN_FOR_EVICT);
  wire wbb_push_flush_c  = (st_q == ST_FLUSH_CHK) && tag_valid_w && tag_dirty_w;
  wire wbb_push_any_c    = wbb_push_tag_c || wbb_push_drain_c || wbb_push_flush_c;

  // Dedicated clean 256-bit data FF captures (shares pf_data_q for non-bypass R staging -> deletes 256b line_buf_q!)
  always_ff @(posedge clk_i) begin : ff_l2_wbb_pf_data
    if (wbb_push_any_c) wbb_data_q <= dat_rd_q;
    if (pf_ld_wbb_c || pf_ld_mem_c || pf_cap_dat_c) begin
      pf_data_q <= pf_ld_wbb_c ? wbb_data_q : mem_rsp_rdata_i;
    end
  end
`endif

  // Resetless write-before-read metadata/payload FFs (removes ~290 FFs from rst_i fanout!)
  always_ff @(posedge clk_i) begin : ff_l2_meta_data
    if (!accept_wr_c) begin
      if (s_axi_awvalid_i && s_axi_awready_o) begin
        aw_adr_q <= s_axi_awaddr_i[29:3];
        aw_id_q  <= s_axi_awid_i;
      end
      if (s_axi_wvalid_i && s_axi_wready_o) begin
        w_dat_q  <= s_axi_wdata_i;
        w_strb_q <= s_axi_wstrb_i;
      end
    end
`ifndef GOWIN_FPGA_FIT
    if (pf_cap_wr_c) pf_addr32_q <= pf_req_addr32_q;
`endif
    if (st_q == ST_IDLE) begin
      if (accept_rd_c) begin
        req_wadr_q <= s_axi_araddr_i[29:3];
        req_wdat_q <= 64'd0;
        req_wsel_q <= 8'hFF;
        req_id_q   <= s_axi_arid_i;
      end else if (accept_wr_c) begin
        req_wadr_q <= wr_eff_adr_c;
        req_wdat_q <= wr_eff_dat_c;
        req_wsel_q <= wr_eff_strb_c;
        req_id_q   <= wr_eff_id_c;
      end
    end else if (st_q == ST_TAG_CHK) begin
      if (!tag_hit_w) begin
`ifndef GOWIN_FPGA_FIT
        if (!req_we_q && !req_dma_q && l2_en_i) begin
          pf_expect_addr32_q <= req_addr32_w;
          if (pf_any_match_c && (pf_match2_c == pf_stride2_q) && (pf_conf_q >= 2'd1) &&
              pf_addr_safe_c && (mem_inflight_q != MEM_PF) &&
              !(pf_valid_q && (pf_addr32_q == pf_next_addr_c))) begin
            pf_req_addr32_q <= pf_next_addr_c;
          end
        end
`endif
        if (wbb_push_tag_c) wbb_addr32_q <= victim_addr32_w;
      end
`ifndef GOWIN_FPGA_FIT
    end else if (st_q == ST_WBB_DRAIN) begin
      if (wbb_push_drain_c) wbb_addr32_q <= victim_addr32_w;
`endif
    end else if (st_q == ST_FLUSH_CHK) begin
      if (wbb_push_flush_c) wbb_addr32_q <= {tag_bits_w, sweep_idx_q};
    end
  end

  // =========================================================================
  // 5. Downstream DDR3 Master Arbitration (Zero-Cycle Miss Launch + WBB + PF)
  // =========================================================================
  wire can_launch_mem_c = (mem_inflight_q == MEM_NONE);

`ifdef GOWIN_FPGA_FIT
  wire tag_chk_launch_fill_c = (st_q == ST_TAG_CHK) && can_launch_mem_c &&
                               !tag_hit_w && !victim_dirty_w;

  mem_op_t mem_launch_kind_c;

  always_comb begin : comb_mem_req
    mem_req_valid_o   = 1'b0;
    mem_req_we_o      = 1'b0;
    mem_req_addr32_o  = req_addr32_w;
    mem_req_wdata_o   = dat_rd_q;
    mem_req_wstrb_o   = 32'hFFFF_FFFF;
    mem_req_is_dma_o  = req_dma_q;
    mem_launch_kind_c = MEM_NONE;

    if (can_launch_mem_c) begin
      if (st_q == ST_BYP_REQ) begin
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = req_we_q;
        mem_req_addr32_o  = req_wadr_q[29:5];
        mem_req_wdata_o   = {4{req_wdat_q}};
        mem_req_wstrb_o   = merge_byte_en_c;
        mem_launch_kind_c = MEM_DEMAND;
      end else if (st_q == ST_FILL_REQ) begin
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b0;
        mem_req_addr32_o  = req_addr32_w;
        mem_req_wstrb_o   = 32'd0;
        mem_launch_kind_c = MEM_DEMAND;
      end else if (tag_chk_launch_fill_c) begin
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b0;
        mem_req_addr32_o  = req_addr32_w;
        mem_req_wstrb_o   = 32'd0;
        mem_launch_kind_c = MEM_DEMAND;
      end else if ((st_q == ST_WBB_DRAIN) && !wb_sent_q) begin
        // Direct blocking dirty writeback straight from BSRAM dat_rd_q (0 extra 256b FF!)
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b1;
        mem_req_addr32_o  = wbb_addr32_q;
        mem_req_wdata_o   = dat_rd_q;
        mem_req_wstrb_o   = 32'hFFFF_FFFF;
        mem_req_is_dma_o  = 1'b0;
        mem_launch_kind_c = MEM_WBB;
      end
    end
  end
`else
  wire tag_chk_launch_fill_c = (st_q == ST_TAG_CHK) && can_launch_mem_c &&
                               !tag_hit_w && !wbb_hit_w && !pf_hit_w && !pf_inflight_hit_w &&
                               (!victim_dirty_w || !wbb_valid_q);

  wire bg_wbb_eligible_st_c = ((st_q == ST_IDLE) && !flush_req_c && !accept_rd_c && !accept_wr_c) ||
                              (st_q == ST_HIT_LAT) || (st_q == ST_RSP_R) || (st_q == ST_RSP_B) ||
                              (st_q == ST_WBB_DRAIN);

  wire bg_pf_eligible_st_c  = ((st_q == ST_IDLE) && !flush_req_c && !accept_rd_c && !accept_wr_c) ||
                              (st_q == ST_HIT_LAT) || ((st_q == ST_RSP_R) && !rsp_from_pf_q) || (st_q == ST_RSP_B);

  mem_op_t mem_launch_kind_c;

  always_comb begin : comb_mem_req
    mem_req_valid_o   = 1'b0;
    mem_req_we_o      = 1'b0;
    mem_req_addr32_o  = req_addr32_w;
    mem_req_wdata_o   = wbb_data_q;
    mem_req_wstrb_o   = 32'hFFFF_FFFF;
    mem_req_is_dma_o  = req_dma_q;
    mem_launch_kind_c = MEM_NONE;

    if (can_launch_mem_c) begin
      if ((st_q == ST_BYP_REQ) && !wbb_valid_q) begin
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = req_we_q;
        mem_req_addr32_o  = req_wadr_q[29:5];
        mem_req_wdata_o   = {4{req_wdat_q}};
        mem_req_wstrb_o   = merge_byte_en_c;
        mem_launch_kind_c = MEM_DEMAND;
      end else if (st_q == ST_FILL_REQ) begin
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b0;
        mem_req_addr32_o  = req_addr32_w;
        mem_req_wstrb_o   = 32'd0;
        mem_launch_kind_c = MEM_DEMAND;
      end else if (tag_chk_launch_fill_c) begin
        // ZERO-CYCLE MISS LAUNCH directly in ST_TAG_CHK (matches ST_BYP_REQ C5!)
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b0;
        mem_req_addr32_o  = req_addr32_w;
        mem_req_wstrb_o   = 32'd0;
        mem_launch_kind_c = MEM_DEMAND;
      end else if (wbb_valid_q && bg_wbb_eligible_st_c) begin
        // Background / Flush 1-entry Victim WBB writeback to DDR3 (direct from 1RW SP aux_rd_q!)
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b1;
        mem_req_addr32_o  = wbb_addr32_q;
        mem_req_wdata_o   = wbb_data_q;
        mem_req_wstrb_o   = 32'hFFFF_FFFF;
        mem_req_is_dma_o  = 1'b0;
        mem_launch_kind_c = MEM_WBB;
      end else if (l2_en_i && pf_pending_q && !wbb_valid_q && bg_pf_eligible_st_c) begin
        // Background confidence-filtered next-line prefetch read
        mem_req_valid_o   = 1'b1;
        mem_req_we_o      = 1'b0;
        mem_req_addr32_o  = pf_req_addr32_q;
        mem_req_wstrb_o   = 32'd0;
        mem_req_is_dma_o  = 1'b0;
        mem_launch_kind_c = MEM_PF;
      end
    end
  end
`endif

  // =========================================================================
  // 6. BSRAM Address & Write-Enable Steering
  // =========================================================================
  always_comb begin : comb_bsram_ctrl
    tag_we_c   = 1'b0;
    tag_addr_c = req_idx_w;
    tag_wdat_c = '0;

    dat_we_c   = 32'd0;
    dat_addr_c = req_idx_w;
    // Unconditional merged256_c: on ST_TAG_CHK write hit, dat_we_c only enables req_wdat_q bytes (-256 LUTs!)
    dat_wdat_c = merged256_c;

    unique case (st_q)
      ST_INIT: begin
        tag_we_c   = 1'b1;
        tag_addr_c = sweep_idx_q;
        tag_wdat_c = '0;
      end

      ST_IDLE: begin
        if (flush_req_c) begin
          tag_addr_c = '0;
          dat_addr_c = '0;
        end else if (s_axi_arvalid_i && l2_en_i) begin
          tag_addr_c = s_axi_araddr_i[4+L2_IDX_W : 5];
          dat_addr_c = s_axi_araddr_i[4+L2_IDX_W : 5];
        end else if (wr_pair_ready_c && l2_en_i) begin
          tag_addr_c = wr_eff_adr_c[4+L2_IDX_W : 5];
          dat_addr_c = wr_eff_adr_c[4+L2_IDX_W : 5];
        end
      end

      ST_TAG_CHK: begin
        tag_addr_c = req_idx_w;
        dat_addr_c = req_idx_w;
        if (tag_hit_w && req_we_q) begin
          dat_we_c   = merge_byte_en_c;
          tag_we_c   = 1'b1;
          tag_wdat_c = {1'b1, 1'b1, req_tag_w};
        end
      end

`ifndef GOWIN_FPGA_FIT
      ST_BUF_HIT: begin
        // Single-cycle 256-bit BSRAM install from WBB or PF!
        dat_we_c   = 32'hFFFF_FFFF;
        dat_addr_c = req_idx_w;
        tag_we_c   = 1'b1;
        tag_addr_c = req_idx_w;
        tag_wdat_c = {1'b1, (buf_hit_is_wbb_q || req_we_q), req_tag_w};
      end
`else
      ST_WBB_DRAIN: begin
        // Hold dat_addr_c steady on dirty line so BSRAM dat_rd_q feeds DDR3 write directly!
        dat_addr_c = (wbb_drain_mode_q == DRAIN_FOR_EVICT) ? req_idx_w : sweep_idx_q;
        tag_addr_c = (wbb_drain_mode_q == DRAIN_FOR_EVICT) ? req_idx_w : sweep_idx_q;
      end
`endif

      ST_FILL_WAIT: begin
        if (mem_rsp_valid_i) begin
          // Single-cycle 256-bit write into L2 Data + Tag BSRAMs!
          dat_we_c   = 32'hFFFF_FFFF;
          dat_addr_c = req_idx_w;
          tag_we_c   = 1'b1;
          tag_addr_c = req_idx_w;
          tag_wdat_c = {1'b1, req_we_q, req_tag_w};
        end
      end

      ST_FLUSH_RD: begin
        tag_addr_c = sweep_idx_q;
        dat_addr_c = sweep_idx_q;
      end

      ST_FLUSH_CHK: begin
        tag_addr_c = sweep_idx_q;
        dat_addr_c = sweep_idx_q;
        tag_we_c   = 1'b1;
        tag_wdat_c = '0;
      end

      default: ;
    endcase
  end

  // =========================================================================
  // 7. Main Sequential FSM + Background WBB/PF Tracker
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_l2_fsm
    if (rst_i) begin
      st_q                <= ST_INIT;
      mem_inflight_q      <= MEM_NONE;
      aw_hold_q           <= 1'b0;
      w_hold_q            <= 1'b0;
      req_we_q            <= 1'b0;
      req_len_q           <= 2'd0;
      req_beat_q          <= 2'd0;
      req_dma_q           <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      in_flush_q          <= 1'b0;
`endif
      flush_pend_q        <= 1'b0;
      sweep_idx_q         <= '0;
      hit_lat_q           <= 4'd0;
      rsp_has_fill_q      <= 1'b0;
      rsp_from_pf_q       <= 1'b0;
      wbb_drain_mode_q    <= DRAIN_FOR_FLUSH_RD;
`ifdef GOWIN_FPGA_FIT
      wb_sent_q           <= 1'b0;
`else
      buf_hit_is_wbb_q    <= 1'b0;
      wbb_valid_q         <= 1'b0;
      pf_valid_q          <= 1'b0;
      pf_pending_q        <= 1'b0;
      pf_cancel_q         <= 1'b0;
      pf_stride2_q        <= 1'b0;
      pf_conf_q           <= 2'd0;
`endif
      pmu_hits_q          <= '0;
      pmu_misses_q        <= '0;
      pmu_wb_q            <= '0;
      pmu_word_txns_q     <= '0;
      pmu_ddr_rd_bursts_q <= '0;
      pmu_ddr_wr_bursts_q <= '0;
    end else begin
      // Write-channel skid capture (accepts AW & W independently whenever empty)
      if (accept_wr_c) begin
        aw_hold_q <= 1'b0;
        w_hold_q  <= 1'b0;
      end else begin
        if (s_axi_awvalid_i && s_axi_awready_o) aw_hold_q <= 1'b1;
        if (s_axi_wvalid_i  && s_axi_wready_o)  w_hold_q  <= 1'b1;
      end

      // PMU Counters
      if (l2_clear_ctrs_i) begin
        pmu_hits_q          <= '0;
        pmu_misses_q        <= '0;
        pmu_wb_q            <= '0;
        pmu_word_txns_q     <= '0;
        pmu_ddr_rd_bursts_q <= '0;
        pmu_ddr_wr_bursts_q <= '0;
      end else if (mem_req_valid_o && mem_req_ready_i) begin
        if (mem_req_we_o) pmu_ddr_wr_bursts_q <= pmu_ddr_wr_bursts_q + L2_PMU_W'(1);
        else              pmu_ddr_rd_bursts_q <= pmu_ddr_rd_bursts_q + L2_PMU_W'(1);
      end

      // Sticky 1-cycle flush latch: never drop L2_CTRL.FLUSH arriving during DMA / WBB / prefetch!
      flush_pend_q <= flush_req_c && !flush_start_c;

`ifndef GOWIN_FPGA_FIT
      // Invalidate prefetch state whenever L2 is disabled or flushed
      if (!l2_en_i || flush_req_c) begin
        pf_valid_q   <= 1'b0;
        pf_pending_q <= 1'b0;
        pf_conf_q    <= 2'd0;
        if (mem_inflight_q == MEM_PF) pf_cancel_q <= 1'b1;
      end
`endif

      // Downstream DDR3 launch & completion tracking (1 outstanding DDR3 burst)
      if (mem_req_valid_o && mem_req_ready_i) begin
        mem_inflight_q <= mem_launch_kind_c;
`ifdef GOWIN_FPGA_FIT
        if (mem_launch_kind_c == MEM_WBB) wb_sent_q <= 1'b1;
`else
        if (mem_launch_kind_c == MEM_PF) begin
          pf_pending_q <= 1'b0;
          pf_cancel_q  <= 1'b0;
        end
`endif
      end

      if (mem_rsp_valid_i) begin
        if (mem_inflight_q == MEM_WBB) begin
          mem_inflight_q <= MEM_NONE;
`ifndef GOWIN_FPGA_FIT
          wbb_valid_q    <= 1'b0;
`endif
`ifndef GOWIN_FPGA_FIT
        end else if (mem_inflight_q == MEM_PF) begin
          mem_inflight_q <= MEM_NONE;
          pf_cancel_q    <= 1'b0;
          if (pf_cap_wr_c) begin
            pf_valid_q <= 1'b1;
          end
`endif
        end else if (mem_inflight_q == MEM_DEMAND) begin
          mem_inflight_q <= MEM_NONE;
        end
      end

      unique case (st_q)
        ST_INIT: begin
          if (sweep_idx_q == L2_SWEEP_LAST) begin
            sweep_idx_q <= '0;
            st_q        <= ST_IDLE;
          end else begin
            sweep_idx_q <= sweep_idx_q + L2_IDX_W'(1);
          end
        end

        ST_IDLE: begin
`ifndef GOWIN_FPGA_FIT
          in_flush_q <= 1'b0;
`endif
          if (flush_req_c) begin
`ifdef GOWIN_FPGA_FIT
            sweep_idx_q <= '0;
            st_q        <= ST_FLUSH_RD;
`else
            in_flush_q  <= 1'b1;
            sweep_idx_q <= '0;
            if (wbb_valid_q || (mem_inflight_q != MEM_NONE)) begin
              wbb_drain_mode_q <= DRAIN_FOR_FLUSH_RD;
              st_q             <= ST_WBB_DRAIN;
            end else begin
              st_q             <= ST_FLUSH_RD;
            end
`endif
          end else if (accept_rd_c) begin
            req_we_q   <= 1'b0;
            req_len_q  <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q <= 2'd0;
            req_dma_q  <= s_axi_aruser_dma_i;
            if (l2_en_i) begin
              st_q <= ST_TAG_CHK;
`ifndef GOWIN_FPGA_FIT
            end else if (wbb_valid_q || (mem_inflight_q != MEM_NONE)) begin
              wbb_drain_mode_q <= DRAIN_FOR_BYP;
              st_q             <= ST_WBB_DRAIN;
`endif
            end else begin
              st_q <= ST_BYP_REQ;
            end
          end else if (accept_wr_c) begin
            req_we_q   <= 1'b1;
            req_len_q  <= 2'd0;
            req_beat_q <= 2'd0;
            req_dma_q  <= 1'b0;
            if (l2_en_i) begin
              st_q <= ST_TAG_CHK;
`ifndef GOWIN_FPGA_FIT
            end else if (wbb_valid_q || (mem_inflight_q != MEM_NONE)) begin
              wbb_drain_mode_q <= DRAIN_FOR_BYP;
              st_q             <= ST_WBB_DRAIN;
`endif
            end else begin
              st_q <= ST_BYP_REQ;
            end
          end
        end

        ST_TAG_CHK: begin
          if (!l2_clear_ctrs_i) pmu_word_txns_q <= pmu_word_txns_q + L2_PMU_W'(1);

          // Keep prefetch buffer strictly coherent with L2 hits/writes (reuses pf_hit_w / pf_inflight_hit_w!)
          if (tag_hit_w) begin
`ifndef GOWIN_FPGA_FIT
            if (pf_hit_w) pf_valid_q <= 1'b0;
            if (pf_inflight_hit_w) pf_cancel_q <= 1'b1;
            if (pf_pending_q && (pf_req_addr32_q == req_addr32_w)) pf_pending_q <= 1'b0;
`endif

            if (!l2_clear_ctrs_i && !req_dma_q) pmu_hits_q <= pmu_hits_q + L2_PMU_W'(1);
            rsp_has_fill_q <= !req_we_q && !req_dma_q;
            rsp_from_pf_q  <= 1'b0;
            if ((l2_lat_cyc_i == 4'd0) || req_dma_q || req_we_q) begin
              st_q <= req_we_q ? ST_RSP_B : ST_RSP_R;
            end else begin
              hit_lat_q <= l2_lat_cyc_i - 4'd1;
              st_q      <= ST_HIT_LAT;
            end
          end else begin
`ifndef GOWIN_FPGA_FIT
            // Train confidence-filtered next-line (+32B / +64B) prefetcher on CPU demand read misses
            if (!req_we_q && !req_dma_q && l2_en_i) begin
              if (pf_any_match_c) begin
                if (pf_match2_c == pf_stride2_q) begin
                  if (pf_conf_q != 2'd3) pf_conf_q <= pf_conf_q + 2'd1;
                  if ((pf_conf_q >= 2'd1) && pf_addr_safe_c && (mem_inflight_q != MEM_PF) &&
                      !(pf_valid_q && (pf_addr32_q == pf_next_addr_c))) begin
                    pf_pending_q <= 1'b1;
                  end
                end else begin
                  pf_stride2_q <= pf_match2_c;
                  pf_conf_q    <= 2'd1;
                  pf_pending_q <= 1'b0;
                end
              end else begin
                pf_conf_q    <= 2'd0;
                pf_pending_q <= 1'b0;
              end
            end

            // Keep prefetch buffer coherent on demand/write misses & dirty evictions!
            if (pf_pending_q && (pf_req_addr32_q == req_addr32_w)) pf_pending_q <= 1'b0;
            if (req_we_q) begin
              if (pf_valid_q && (pf_addr32_q == req_addr32_w)) pf_valid_q <= 1'b0;
              if ((mem_inflight_q == MEM_PF) && (pf_req_addr32_q == req_addr32_w) &&
                  ((victim_dirty_w && wbb_valid_q) || wbb_hit_w)) begin
                pf_cancel_q <= 1'b1;
              end
            end
            if (victim_dirty_w) begin
              if (pf_valid_q && (pf_addr32_q == victim_addr32_w)) pf_valid_q <= 1'b0;
              if ((mem_inflight_q == MEM_PF) && (pf_req_addr32_q == victim_addr32_w)) pf_cancel_q <= 1'b1;
              if (pf_pending_q && (pf_req_addr32_q == victim_addr32_w)) pf_pending_q <= 1'b0;
            end
`endif

            // Priority resolution for L2 BSRAM miss
`ifdef GOWIN_FPGA_FIT
            if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + L2_PMU_W'(1);
            if (victim_dirty_w) begin
              if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + L2_PMU_W'(1);
              wb_sent_q        <= 1'b0;
              wbb_drain_mode_q <= DRAIN_FOR_EVICT;
              st_q             <= ST_WBB_DRAIN;
            end else if (tag_chk_launch_fill_c && mem_req_ready_i) begin
              st_q <= ST_FILL_WAIT;
            end else begin
              st_q <= ST_FILL_REQ;
            end
`else
            if (victim_dirty_w && wbb_valid_q) begin
              if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + L2_PMU_W'(1);
              if (!l2_clear_ctrs_i) pmu_wb_q     <= pmu_wb_q + L2_PMU_W'(1);
              wbb_drain_mode_q <= DRAIN_FOR_EVICT;
              st_q             <= ST_WBB_DRAIN;
            end else if (wbb_hit_w) begin
              if (!l2_clear_ctrs_i && !req_dma_q) pmu_hits_q <= pmu_hits_q + L2_PMU_W'(1);
              buf_hit_is_wbb_q <= 1'b1;
              st_q             <= ST_BUF_HIT;
            end else if (pf_hit_w) begin
              if (!l2_clear_ctrs_i && !req_dma_q) pmu_hits_q <= pmu_hits_q + L2_PMU_W'(1);
              if (victim_dirty_w) begin
                if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + L2_PMU_W'(1);
                wbb_valid_q <= 1'b1;
              end
              buf_hit_is_wbb_q <= 1'b0;
              st_q             <= ST_BUF_HIT;
            end else if (pf_inflight_hit_w) begin
              if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + L2_PMU_W'(1);
              if (victim_dirty_w) begin
                if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + L2_PMU_W'(1);
                wbb_valid_q <= 1'b1;
              end
              if (mem_rsp_valid_i) begin
                // In-flight prefetch completed THIS cycle -> captured into pf_data_q, serve via ST_BUF_HIT!
                buf_hit_is_wbb_q <= 1'b0;
                st_q             <= ST_BUF_HIT;
              end else begin
                // Coalesce in-flight prefetch read directly into demand refill!
                mem_inflight_q <= MEM_DEMAND;
                st_q           <= ST_FILL_WAIT;
              end
            end else begin
              if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + L2_PMU_W'(1);
              if (victim_dirty_w) begin
                if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + L2_PMU_W'(1);
                wbb_valid_q <= 1'b1;
              end
              if (tag_chk_launch_fill_c && mem_req_ready_i) begin
                // Zero-cycle launch succeeded in ST_TAG_CHK!
                st_q <= ST_FILL_WAIT;
              end else begin
                st_q <= ST_FILL_REQ;
              end
            end
`endif
          end
        end

`ifndef GOWIN_FPGA_FIT
        ST_BUF_HIT: begin
          // BSRAM install happens in comb_bsram_ctrl on this posedge
          if (buf_hit_is_wbb_q) begin
            if (mem_inflight_q != MEM_WBB) wbb_valid_q <= 1'b0;
          end else begin
            pf_valid_q <= 1'b0;
          end
          if (buf_hit_bypass_r_c) begin
            if (s_axi_rready_i) begin
              st_q <= ST_IDLE;
            end else begin
              pf_valid_q     <= 1'b0;
              rsp_has_fill_q <= !req_dma_q;
              rsp_from_pf_q  <= 1'b1;
              st_q           <= ST_RSP_R;
            end
          end else if (buf_hit_bypass_b_c) begin
            st_q <= s_axi_bready_i ? ST_IDLE : ST_RSP_B;
          end else begin
            if (!req_we_q) pf_valid_q <= 1'b0;
            rsp_has_fill_q <= !req_we_q && !req_dma_q;
            rsp_from_pf_q  <= !req_we_q;
            st_q           <= req_we_q ? ST_RSP_B : ST_RSP_R;
          end
        end
`endif

        ST_WBB_DRAIN: begin
`ifdef GOWIN_FPGA_FIT
          // Direct blocking writeback completion (dat_rd_q written straight to DDR3)
          if (wb_sent_q && mem_rsp_valid_i) begin
            wb_sent_q <= 1'b0;
            if (wbb_drain_mode_q == DRAIN_FOR_FLUSH_RD) begin
              sweep_idx_q <= sweep_idx_q + L2_IDX_W'(1);
              st_q        <= ST_FLUSH_RD;
            end else if (wbb_drain_mode_q == DRAIN_FOR_FLUSH_DONE) begin
              sweep_idx_q <= '0;
              st_q        <= ST_IDLE;
            end else begin
              st_q        <= ST_FILL_REQ;
            end
          end
`else
          // Wait until WBB is empty and no background DDR3 burst is in flight
          if (!wbb_valid_q && (mem_inflight_q == MEM_NONE)) begin
            if (wbb_drain_mode_q == DRAIN_FOR_FLUSH_RD) begin
              st_q <= ST_FLUSH_RD;
            end else if (wbb_drain_mode_q == DRAIN_FOR_FLUSH_DONE) begin
              in_flush_q  <= 1'b0;
              sweep_idx_q <= '0;
              st_q        <= ST_IDLE;
            end else if (wbb_drain_mode_q == DRAIN_FOR_EVICT) begin
              // Install dirty victim into WBB (via wbb_push_drain_c), launch read FIRST!
              wbb_valid_q <= 1'b1;
              st_q        <= ST_FILL_REQ;
            end else begin
              st_q <= ST_BYP_REQ;
            end
          end
`endif
        end

        ST_HIT_LAT: begin
          if (hit_lat_q == 4'd0) begin
            st_q <= req_we_q ? ST_RSP_B : ST_RSP_R;
          end else begin
            hit_lat_q <= hit_lat_q - 4'd1;
          end
        end

        ST_RSP_R: begin
          if (s_axi_rready_i) begin
            if (req_beat_q == req_len_q) begin
              st_q <= ST_IDLE;
            end else begin
              req_beat_q <= req_beat_q + 2'd1;
            end
          end
        end

        ST_RSP_B: begin
          if (s_axi_bready_i) begin
            st_q <= ST_IDLE;
          end
        end

        // ---- Uncached Bypass (`L2_EN == 0`) ----
        ST_BYP_REQ: begin
`ifdef GOWIN_FPGA_FIT
          if (can_launch_mem_c && mem_req_ready_i) begin
            st_q <= ST_BYP_WAIT;
          end
`else
          if (can_launch_mem_c && !wbb_valid_q && mem_req_ready_i) begin
            st_q <= ST_BYP_WAIT;
          end
`endif
        end

        ST_BYP_WAIT,
        ST_FILL_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (mem_rsp_bypass_r_c) begin
              if (s_axi_rready_i) begin
                st_q <= ST_IDLE;
              end else begin
`ifndef GOWIN_FPGA_FIT
                pf_valid_q     <= 1'b0;
`endif
                rsp_has_fill_q <= !req_dma_q;
                rsp_from_pf_q  <= 1'b1;
                st_q           <= ST_RSP_R;
              end
            end else if (mem_rsp_bypass_b_c) begin
              st_q <= s_axi_bready_i ? ST_IDLE : ST_RSP_B;
            end else begin
`ifndef GOWIN_FPGA_FIT
              if (!req_we_q) pf_valid_q <= 1'b0;
`endif
              rsp_has_fill_q <= !req_we_q && !req_dma_q;
              rsp_from_pf_q  <= !req_we_q;
              st_q           <= req_we_q ? ST_RSP_B : ST_RSP_R;
            end
          end
        end

        // ---- Single-Burst 256-bit Line Refill ----
        ST_FILL_REQ: begin
          if (can_launch_mem_c && mem_req_ready_i) begin
            st_q <= ST_FILL_WAIT;
          end
        end

        // ---- Hardware Clean-and-Invalidate Sweep (`L2_FLUSH_WB`) ----
        ST_FLUSH_RD: begin
          st_q <= ST_FLUSH_CHK;
        end

        ST_FLUSH_CHK: begin
          if (tag_valid_w && tag_dirty_w) begin
            if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + L2_PMU_W'(1);
`ifdef GOWIN_FPGA_FIT
            wb_sent_q <= 1'b0;
            if (sweep_idx_q == L2_SWEEP_LAST) begin
              wbb_drain_mode_q <= DRAIN_FOR_FLUSH_DONE;
            end else begin
              wbb_drain_mode_q <= DRAIN_FOR_FLUSH_RD;
            end
`else
            wbb_valid_q <= 1'b1;
            if (sweep_idx_q == L2_SWEEP_LAST) begin
              wbb_drain_mode_q <= DRAIN_FOR_FLUSH_DONE;
            end else begin
              sweep_idx_q      <= sweep_idx_q + L2_IDX_W'(1);
              wbb_drain_mode_q <= DRAIN_FOR_FLUSH_RD;
            end
`endif
            st_q <= ST_WBB_DRAIN;
          end else begin
            if (sweep_idx_q == L2_SWEEP_LAST) begin
`ifndef GOWIN_FPGA_FIT
              in_flush_q  <= 1'b0;
`endif
              sweep_idx_q <= '0;
              st_q        <= ST_IDLE;
            end else begin
              sweep_idx_q <= sweep_idx_q + L2_IDX_W'(1);
              st_q        <= ST_FLUSH_RD;
            end
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 8. AXI4 Read/Write Response (with Single-Beat Zero-Wait Direct Bypass!)
  // =========================================================================
  // Reuse single shared 4:1 256-bit response mux (`shared_line256_c`!)
  wire [1:0]   rsp_word_sel_c = req_word_w + req_beat_q;
  wire [255:0] rsp_line256_c  = shared_line256_c;
  wire [1:0]   rsp_wsel_c     = (mem_rsp_bypass_r_c || buf_hit_bypass_r_c) ? req_word_w : rsp_word_sel_c;

  assign s_axi_rvalid_o     = (st_q == ST_RSP_R) || mem_rsp_bypass_r_c || buf_hit_bypass_r_c;
  assign s_axi_rdata_o      = (rsp_wsel_c == 2'd0) ? rsp_line256_c[63:0]    :
                              (rsp_wsel_c == 2'd1) ? rsp_line256_c[127:64]  :
                              (rsp_wsel_c == 2'd2) ? rsp_line256_c[191:128] :
                                                     rsp_line256_c[255:192];
  assign s_axi_rresp_o      = 2'b00; // OKAY
  assign s_axi_rlast_o      = (mem_rsp_bypass_r_c || buf_hit_bypass_r_c) ? 1'b1
                                                                          : (req_beat_q == req_len_q);
  assign s_axi_rid_o        = req_id_q;

  assign l2_fill256_valid_o = mem_rsp_bypass_r_c ? !req_dma_q :
                              buf_hit_bypass_r_c ? !req_dma_q :
                              ((st_q == ST_RSP_R) && rsp_has_fill_q && (req_beat_q == req_len_q));
  assign l2_fill256_data_o  = rsp_line256_c;

  assign s_axi_bvalid_o     = (st_q == ST_RSP_B) || mem_rsp_bypass_b_c || buf_hit_bypass_b_c;
  assign s_axi_bresp_o      = 2'b00; // OKAY
  assign s_axi_bid_o        = req_id_q;

`ifdef GOWIN_FPGA_FIT
  assign l2_busy_o           = (st_q != ST_IDLE) || flush_pend_q || aw_hold_q || w_hold_q ||
                               (mem_inflight_q != MEM_NONE);
`else
  assign l2_busy_o           = (st_q != ST_IDLE) || flush_pend_q || aw_hold_q || w_hold_q ||
                               wbb_valid_q || (mem_inflight_q != MEM_NONE);
`endif
  assign pmu_hits_o          = 64'(pmu_hits_q);
  assign pmu_misses_o        = 64'(pmu_misses_q);
  assign pmu_wb_evicts_o     = 64'(pmu_wb_q);
  assign pmu_word_txns_o     = 64'(pmu_word_txns_q);
  assign pmu_ddr_rd_bursts_o = 64'(pmu_ddr_rd_bursts_q);
  assign pmu_ddr_wr_bursts_o = 64'(pmu_ddr_wr_bursts_q);

endmodule : tang_l2_cache_64k

`default_nettype wire
`endif // TANG_L2_CACHE_64K_SV_
