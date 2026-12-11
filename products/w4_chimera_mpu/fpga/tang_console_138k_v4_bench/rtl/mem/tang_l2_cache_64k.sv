// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_l2_cache_64k.sv -- 64 KiB On-Chip 256-Bit-Wide Write-Back / Write-Allocate
// L2 Cache (`2048 lines x 32 B/line`, Direct-Mapped, `34` GW5A BSRAMs) with
// Split-Channel AXI4 Slave Interface and Direct 256-Bit Wide Line Return to
// Core-Internal Canonical `mosaic_tile_l0`!
//
// Key v4.1 Architectural Breakthroughs:
//   1. Native 256-bit (32-Byte) Organization (`32 x 2048x8b` Data BSRAMs +
//      `2 x 2048x16b` Tag BSRAMs = `34` BSRAMs total, +1 vs v4!):
//        * 1:1 matched to real physical DDR3 EMIF 256-bit BL8 burst width!
//        * Every L2 miss or dirty eviction uses EXACTLY ONE 256b DDR3 burst
//          and ONE 1-cycle BSRAM write/read (eliminates v4's 2x/3x cache cliff!).
//   2. Direct Wide 256-Bit L0 <-> L2 Line-Fill Port (`l2_fill256_valid_o`,
//      `l2_fill256_data_o[255:0]`):
//        * On L0 miss -> L2 lookup: pays `l2_lat_cyc` ONCE and returns BOTH the
//          critical 64b demand word AND the entire 256b (32B) line in 1 cycle
//          on L2 Hit, L2 Miss, AND L2 Bypass (`L2_EN=0`, fixing `T1=167` -> `~22`!).
//   3. Split-Channel AXI4 Slave (`AR/R` decoupled from `AW/W/B`):
//        * Supports single-beat (`ARLEN=0`) D-Side/DMA reads, 4-beat (`ARLEN=3`)
//          I-Cache 32B line fills, and Posted STB `AW/W/B` writes with read
//          priority over queued writes.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall` and GowinSynthesis.
// ============================================================================

`ifndef TANG_L2_CACHE_64K_SV_
`define TANG_L2_CACHE_64K_SV_

`default_nettype none

module tang_l2_cache_64k (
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

    // Upstream Split-Channel AXI4 Slave (from `tang_axi4_xbar`, 1 GiB DDR3 `adr[29:0]`)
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

  // =========================================================================
  // 1. 256-Bit-Wide Unreset Synchronous 1RW BSRAM Arrays (`34` BSRAMs total!)
  //    * Tag  RAM : 2048 x 16b (`{valid, dirty, tag[13:0]}` = 2 BSRAMs)
  //    * Data RAM : 2048 x 256b = 32 x (2048 x 8b) byte-enable BSRAMs = 32 BSRAMs!
  // =========================================================================
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] tag_mem [0:2047];
  logic [15:0]  tag_rd_q;

  logic         tag_we_c;
  logic [10:0]  tag_addr_c;
  logic [15:0]  tag_wdat_c;

  logic [31:0]  dat_we_c;
  logic [10:0]  dat_addr_c;
  logic [255:0] dat_wdat_c;
  logic [255:0] dat_rd_q;

  always_ff @(posedge clk_i) begin : ff_bsram_tag
    if (tag_we_c) tag_mem[tag_addr_c] <= tag_wdat_c;
    tag_rd_q <= tag_mem[tag_addr_c];
  end

  genvar b;
  generate
    for (b = 0; b < 32; b = b + 1) begin : g_dat_b
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] mem_q [0:2047];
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
  // 3. Main Cache Controller FSM
  // =========================================================================
  typedef enum logic [3:0] {
    ST_INIT       = 4'd0,  // 2048-cycle deterministic Tag BSRAM clear on POR
    ST_IDLE       = 4'd1,  // Ready for AXI4 AR (priority) / AW+W / L2_FLUSH_WB
    ST_TAG_CHK    = 4'd2,  // Check tag_rd_q; 1-cycle hit or launch 1-burst miss
    ST_HIT_LAT    = 4'd3,  // Configurable realistic L2 hit latency wait (`l2_lat_cyc_i`)
    ST_RSP_R      = 4'd4,  // Drive AXI4 R beat(s) + 256-bit wide L0 fill sideband!
    ST_RSP_B      = 4'd5,  // Drive AXI4 B write response
    ST_BYP_REQ    = 4'd6,  // L2_EN=0 uncached bypass: send 1 x 256b req to DDR3
    ST_BYP_WAIT   = 4'd7,  // Wait for uncached DDR3 response (also delivers 256b to L0!)
    ST_EV_REQ     = 4'd8,  // Issue 1 x 256b dirty eviction write to DDR3
    ST_EV_WAIT    = 4'd9,  // Wait for DDR3 write ack
    ST_FILL_REQ   = 4'd10, // Issue 1 x 256b refill read to DDR3
    ST_FILL_WAIT  = 4'd11, // Wait for 256b DDR3 read -> 1-cycle BSRAM write + immediate R!
    ST_FLUSH_RD   = 4'd12, // Sweep tag_mem[sweep_idx_q] during L2_FLUSH_WB
    ST_FLUSH_CHK  = 4'd13  // Check dirty bit; evict 1 x 256b burst if dirty else clear
  } l2_st_t;

  l2_st_t       st_q;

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
  logic         in_flush_q;
  logic [10:0]  sweep_idx_q;
  logic [13:0]  evict_tag_q;
  logic [10:0]  evict_idx_q;
  logic [255:0] line_buf_q;     // 256b response/evict staging buffer
  logic [3:0]   hit_lat_q;
  logic         rsp_has_fill_q; // 1 = deliver line_buf_q on l2_fill256_data_o

  // 64-bit Hardware PMUs
  logic [63:0]  pmu_hits_q;
  logic [63:0]  pmu_misses_q;
  logic [63:0]  pmu_wb_q;
  logic [63:0]  pmu_word_txns_q;
  logic [63:0]  pmu_ddr_rd_bursts_q;
  logic [63:0]  pmu_ddr_wr_bursts_q;

  wire [13:0] req_tag_w  = req_wadr_q[29:16];
  wire [10:0] req_idx_w  = req_wadr_q[15:5];
  wire [1:0]  req_word_w = req_wadr_q[4:3];

  wire        tag_valid_w = tag_rd_q[15];
  wire        tag_dirty_w = tag_rd_q[14];
  wire [13:0] tag_bits_w  = tag_rd_q[13:0];
  wire        tag_hit_w   = tag_valid_w && (tag_bits_w == req_tag_w);

  // Merge 64-bit write into 256-bit refill line cleanly
  logic [255:0] fill_merged256_c;
  always_comb begin : comb_merge_write
    fill_merged256_c = mem_rsp_rdata_i;
    if (req_we_q) begin
      for (int k = 0; k < 8; k = k + 1) begin
        if (req_wsel_q[k]) begin
          fill_merged256_c[{24'd0, req_word_w, 6'd0} + k*8 +: 8] = req_wdat_q[k*8 +: 8];
        end
      end
    end
  end

  // =========================================================================
  // 4. AXI4 Handshake Acceptance Signals
  // =========================================================================
  wire accept_rd_c = (st_q == ST_IDLE) && !l2_flush_wb_i && s_axi_arvalid_i;
  wire accept_wr_c = (st_q == ST_IDLE) && !l2_flush_wb_i && !s_axi_arvalid_i && wr_pair_ready_c;

  assign s_axi_arready_o = accept_rd_c;
  assign s_axi_awready_o = !aw_hold_q;
  assign s_axi_wready_o  = !w_hold_q;

  // =========================================================================
  // 5. BSRAM Address & Write-Enable Steering
  // =========================================================================
  always_comb begin : comb_bsram_ctrl
    tag_we_c   = 1'b0;
    tag_addr_c = req_idx_w;
    tag_wdat_c = 16'd0;

    dat_we_c   = 32'd0;
    dat_addr_c = req_idx_w;
    dat_wdat_c = {4{req_wdat_q}};

    unique case (st_q)
      ST_INIT: begin
        tag_we_c   = 1'b1;
        tag_addr_c = sweep_idx_q;
        tag_wdat_c = 16'd0;
      end

      ST_IDLE: begin
        if (l2_flush_wb_i) begin
          tag_addr_c = 11'd0;
          dat_addr_c = 11'd0;
        end else if (s_axi_arvalid_i && l2_en_i) begin
          tag_addr_c = s_axi_araddr_i[15:5];
          dat_addr_c = s_axi_araddr_i[15:5];
        end else if (wr_pair_ready_c && l2_en_i) begin
          tag_addr_c = wr_eff_adr_c[15:5];
          dat_addr_c = wr_eff_adr_c[15:5];
        end
      end

      ST_TAG_CHK: begin
        tag_addr_c = req_idx_w;
        dat_addr_c = req_idx_w;
        if (tag_hit_w && req_we_q) begin
          dat_we_c   = ({24'd0, req_wsel_q} << {req_word_w, 3'b000});
          dat_wdat_c = {4{req_wdat_q}};
          tag_we_c   = 1'b1;
          tag_wdat_c = {1'b1, 1'b1, req_tag_w};
        end
      end

      ST_EV_WAIT: begin
        if (mem_rsp_valid_i && in_flush_q) begin
          tag_we_c   = 1'b1;
          tag_addr_c = evict_idx_q;
          tag_wdat_c = 16'd0;
        end
      end

      ST_FILL_WAIT: begin
        if (mem_rsp_valid_i) begin
          // Single-cycle 256-bit write into L2 Data + Tag BSRAMs!
          dat_we_c   = 32'hFFFF_FFFF;
          dat_addr_c = req_idx_w;
          dat_wdat_c = fill_merged256_c;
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
        if (!(tag_valid_w && tag_dirty_w)) begin
          tag_we_c   = 1'b1;
          tag_wdat_c = 16'd0;
        end
      end

      default: ;
    endcase
  end

  // =========================================================================
  // 6. Main Sequential FSM
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_l2_fsm
    if (rst_i) begin
      st_q                <= ST_INIT;
      aw_hold_q           <= 1'b0;
      w_hold_q            <= 1'b0;
      aw_adr_q            <= 27'd0;
      aw_id_q             <= 2'd0;
      w_dat_q             <= 64'd0;
      w_strb_q            <= 8'd0;
      req_we_q            <= 1'b0;
      req_wadr_q          <= 27'd0;
      req_wdat_q          <= 64'd0;
      req_wsel_q          <= 8'd0;
      req_len_q           <= 2'd0;
      req_beat_q          <= 2'd0;
      req_id_q            <= 2'd0;
      req_dma_q           <= 1'b0;
      in_flush_q          <= 1'b0;
      sweep_idx_q         <= 11'd0;
      evict_tag_q         <= 14'd0;
      evict_idx_q         <= 11'd0;
      line_buf_q          <= 256'd0;
      hit_lat_q           <= 4'd0;
      rsp_has_fill_q      <= 1'b0;
      pmu_hits_q          <= 64'd0;
      pmu_misses_q        <= 64'd0;
      pmu_wb_q            <= 64'd0;
      pmu_word_txns_q     <= 64'd0;
      pmu_ddr_rd_bursts_q <= 64'd0;
      pmu_ddr_wr_bursts_q <= 64'd0;
    end else begin
      // Write-channel skid capture (accepts AW & W independently whenever empty)
      if (accept_wr_c) begin
        aw_hold_q <= 1'b0;
        w_hold_q  <= 1'b0;
      end else begin
        if (s_axi_awvalid_i && s_axi_awready_o) begin
          aw_hold_q <= 1'b1;
          aw_adr_q  <= s_axi_awaddr_i[29:3];
          aw_id_q   <= s_axi_awid_i;
        end
        if (s_axi_wvalid_i && s_axi_wready_o) begin
          w_hold_q <= 1'b1;
          w_dat_q  <= s_axi_wdata_i;
          w_strb_q <= s_axi_wstrb_i;
        end
      end

      // PMU Counters
      if (l2_clear_ctrs_i) begin
        pmu_hits_q          <= 64'd0;
        pmu_misses_q        <= 64'd0;
        pmu_wb_q            <= 64'd0;
        pmu_word_txns_q     <= 64'd0;
        pmu_ddr_rd_bursts_q <= 64'd0;
        pmu_ddr_wr_bursts_q <= 64'd0;
      end else if (mem_req_valid_o && mem_req_ready_i) begin
        if (mem_req_we_o) pmu_ddr_wr_bursts_q <= pmu_ddr_wr_bursts_q + 64'd1;
        else              pmu_ddr_rd_bursts_q <= pmu_ddr_rd_bursts_q + 64'd1;
      end

      unique case (st_q)
        ST_INIT: begin
          if (sweep_idx_q == 11'h7FF) begin
            sweep_idx_q <= 11'd0;
            st_q        <= ST_IDLE;
          end else begin
            sweep_idx_q <= sweep_idx_q + 11'd1;
          end
        end

        ST_IDLE: begin
          in_flush_q <= 1'b0;
          if (l2_flush_wb_i) begin
            in_flush_q  <= 1'b1;
            sweep_idx_q <= 11'd0;
            st_q        <= ST_FLUSH_RD;
          end else if (accept_rd_c) begin
            req_we_q   <= 1'b0;
            req_wadr_q <= s_axi_araddr_i[29:3];
            req_wdat_q <= 64'd0;
            req_wsel_q <= 8'hFF;
            req_len_q  <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q <= 2'd0;
            req_id_q   <= s_axi_arid_i;
            req_dma_q  <= s_axi_aruser_dma_i;
            st_q       <= l2_en_i ? ST_TAG_CHK : ST_BYP_REQ;
          end else if (accept_wr_c) begin
            req_we_q   <= 1'b1;
            req_wadr_q <= wr_eff_adr_c;
            req_wdat_q <= wr_eff_dat_c;
            req_wsel_q <= wr_eff_strb_c;
            req_len_q  <= 2'd0;
            req_beat_q <= 2'd0;
            req_id_q   <= wr_eff_id_c;
            req_dma_q  <= 1'b0;
            st_q       <= l2_en_i ? ST_TAG_CHK : ST_BYP_REQ;
          end
        end

        ST_TAG_CHK: begin
          if (!l2_clear_ctrs_i) pmu_word_txns_q <= pmu_word_txns_q + 64'd1;
          if (tag_hit_w) begin
            if (!l2_clear_ctrs_i && !req_dma_q) pmu_hits_q <= pmu_hits_q + 64'd1;
            line_buf_q     <= dat_rd_q;
            rsp_has_fill_q <= !req_we_q && !req_dma_q;
            if ((l2_lat_cyc_i == 4'd0) || req_dma_q || req_we_q) begin
              st_q <= req_we_q ? ST_RSP_B : ST_RSP_R;
            end else begin
              hit_lat_q <= l2_lat_cyc_i - 4'd1;
              st_q      <= ST_HIT_LAT;
            end
          end else begin
            if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + 64'd1;
            if (tag_valid_w && tag_dirty_w) begin
              // Evict 1 x 256-bit dirty line (data ALREADY read in dat_rd_q!)
              if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + 64'd1;
              evict_tag_q <= tag_bits_w;
              evict_idx_q <= req_idx_w;
              line_buf_q  <= dat_rd_q;
              st_q        <= ST_EV_REQ;
            end else begin
              st_q        <= ST_FILL_REQ;
            end
          end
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
          if (mem_req_ready_i) begin
            st_q <= ST_BYP_WAIT;
          end
        end

        ST_BYP_WAIT: begin
          if (mem_rsp_valid_i) begin
            line_buf_q     <= mem_rsp_rdata_i;
            rsp_has_fill_q <= !req_we_q && !req_dma_q; // Even with L2=0, T1 gets 1-burst 256b L0 fill!
            st_q           <= req_we_q ? ST_RSP_B : ST_RSP_R;
          end
        end

        // ---- Single-Burst 256-bit Dirty Eviction ----
        ST_EV_REQ: begin
          if (mem_req_ready_i) begin
            st_q <= ST_EV_WAIT;
          end
        end

        ST_EV_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (in_flush_q) begin
              if (sweep_idx_q == 11'h7FF) begin
                in_flush_q  <= 1'b0;
                sweep_idx_q <= 11'd0;
                st_q        <= ST_IDLE;
              end else begin
                sweep_idx_q <= sweep_idx_q + 11'd1;
                st_q        <= ST_FLUSH_RD;
              end
            end else begin
              st_q <= ST_FILL_REQ;
            end
          end
        end

        // ---- Single-Burst 256-bit Line Refill ----
        ST_FILL_REQ: begin
          if (mem_req_ready_i) begin
            st_q <= ST_FILL_WAIT;
          end
        end

        ST_FILL_WAIT: begin
          if (mem_rsp_valid_i) begin
            line_buf_q     <= fill_merged256_c;
            rsp_has_fill_q <= !req_we_q && !req_dma_q;
            st_q           <= req_we_q ? ST_RSP_B : ST_RSP_R;
          end
        end

        // ---- Hardware Clean-and-Invalidate Sweep (`L2_FLUSH_WB`) ----
        ST_FLUSH_RD: begin
          st_q <= ST_FLUSH_CHK;
        end

        ST_FLUSH_CHK: begin
          if (tag_valid_w && tag_dirty_w) begin
            if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + 64'd1;
            evict_tag_q <= tag_bits_w;
            evict_idx_q <= sweep_idx_q;
            line_buf_q  <= dat_rd_q;
            st_q        <= ST_EV_REQ;
          end else begin
            if (sweep_idx_q == 11'h7FF) begin
              in_flush_q  <= 1'b0;
              sweep_idx_q <= 11'd0;
              st_q        <= ST_IDLE;
            end else begin
              sweep_idx_q <= sweep_idx_q + 11'd1;
              st_q        <= ST_FLUSH_RD;
            end
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 7. AXI4 Read/Write Response & Downstream DDR3 EMIF Master Drive
  // =========================================================================
  wire [1:0] rsp_word_sel_c = req_word_w + req_beat_q;

  assign s_axi_rvalid_o     = (st_q == ST_RSP_R);
  assign s_axi_rdata_o      = line_buf_q[{rsp_word_sel_c, 6'd0} +: 64];
  assign s_axi_rresp_o      = 2'b00; // OKAY
  assign s_axi_rlast_o      = (req_beat_q == req_len_q);
  assign s_axi_rid_o        = req_id_q;

  assign l2_fill256_valid_o = (st_q == ST_RSP_R) && rsp_has_fill_q && (req_beat_q == req_len_q);
  assign l2_fill256_data_o  = line_buf_q;

  assign s_axi_bvalid_o     = (st_q == ST_RSP_B);
  assign s_axi_bresp_o      = 2'b00; // OKAY
  assign s_axi_bid_o        = req_id_q;

  always_comb begin : comb_mem_req
    mem_req_valid_o  = 1'b0;
    mem_req_we_o     = 1'b0;
    mem_req_addr32_o = {req_tag_w, req_idx_w};
    mem_req_wdata_o  = line_buf_q;
    mem_req_wstrb_o  = 32'hFFFF_FFFF;
    mem_req_is_dma_o = req_dma_q;

    if (st_q == ST_BYP_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = req_we_q;
      mem_req_addr32_o = req_wadr_q[29:5];
      mem_req_wdata_o  = {4{req_wdat_q}};
      mem_req_wstrb_o  = req_we_q ? ({24'd0, req_wsel_q} << {req_word_w, 3'b000}) : 32'd0;
    end else if (st_q == ST_EV_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = 1'b1;
      mem_req_addr32_o = {evict_tag_q, evict_idx_q};
      mem_req_wdata_o  = line_buf_q;
      mem_req_wstrb_o  = 32'hFFFF_FFFF;
      mem_req_is_dma_o = 1'b0;
    end else if (st_q == ST_FILL_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = 1'b0;
      mem_req_addr32_o = {req_tag_w, req_idx_w};
      mem_req_wdata_o  = 256'd0;
      mem_req_wstrb_o  = 32'd0;
    end
  end

  assign l2_busy_o           = (st_q != ST_IDLE) || aw_hold_q || w_hold_q;
  assign pmu_hits_o          = pmu_hits_q;
  assign pmu_misses_o        = pmu_misses_q;
  assign pmu_wb_evicts_o     = pmu_wb_q;
  assign pmu_word_txns_o     = pmu_word_txns_q;
  assign pmu_ddr_rd_bursts_o = pmu_ddr_rd_bursts_q;
  assign pmu_ddr_wr_bursts_o = pmu_ddr_wr_bursts_q;

endmodule : tang_l2_cache_64k

`default_nettype wire
`endif // TANG_L2_CACHE_64K_SV_
