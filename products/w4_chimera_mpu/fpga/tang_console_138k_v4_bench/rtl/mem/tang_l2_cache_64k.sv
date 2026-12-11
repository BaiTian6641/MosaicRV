// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_l2_cache_64k.sv -- 64 KiB On-Chip BSRAM Write-Back / Write-Allocate
// L2 Cache (`1024 lines x 64 B/line`, Direct-Mapped, `33 BSRAMs`) bridging
// canonical `mosaic_tile_l0` (2 KiB L0) + ST7735S LCD DMA to REAL 1 GiB DDR3
// SDRAM (`2x SK hynix H5TQ4G63EFR-RDC`, 256-bit / 32-byte native EMIF bursts).
//
// Microarchitecture:
//   * Data RAM : 8192 x 64b (`8` byte-enable 1RW banks = `32 x SP/SDPX9B` BSRAMs)
//   * Tag  RAM : 1024 x 16b (`{valid, dirty, tag[13:0]}` = `1 x SP` BSRAM)
//     -> Total = 33 BSRAMs (9.7% of GW5AST-138B), 0 soft-FF tag/valid arrays!
//   * Startup  : 1024-cycle deterministic `ST_INIT` clears Tag BSRAM to 0.
//   * Policy   : Write-Back + Write-Allocate on 64B lines (`2 x 256b` DDR3 bursts).
//   * Bypass   : When `l2_en_i == 1'b0`, passes 64-bit reads/writes directly to
//                DDR3 EMIF (used by honest uncached `[BOOT] DDR3_MEMTEST` and
//                3-tier `l0bench`!).
//   * Flush    : `l2_flush_wb_i` sweeps all 1024 lines, writes back every
//                `valid && dirty` line to physical DDR3, and invalidates all tags.
//   * Zero latches, zero $div/$mod, Verilator -Wall & GowinSynthesis clean.
// ============================================================================

`ifndef TANG_L2_CACHE_64K_SV_
`define TANG_L2_CACHE_64K_SV_

`default_nettype none

module tang_l2_cache_64k (
    input  logic         clk_i,
    input  logic         rst_i,

    // Runtime MMIO Controls & PMU Telemetry (`0x1005_0040 .. 0x1005_0058`)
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

    // Upstream 64-bit Wishbone B4 Slave (from canonical `mosaic_tile_l0` + LCD DMA)
    input  logic         wb_cyc_i,
    input  logic         wb_stb_i,
    input  logic         wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0]  wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0]  wb_dat_i,
    input  logic [7:0]   wb_sel_i,
    input  logic         is_dma_i,
    output logic         wb_stall_o,
    output logic         wb_ack_o,
    output logic         wb_err_o,
    output logic [63:0]  wb_dat_o,

    // Downstream 256-bit (32-Byte) Burst Master (to `tang_ddr3_subsys` / Real DDR3 EMIF)
    output logic         mem_req_valid_o,
    input  logic         mem_req_ready_i,
    output logic         mem_req_we_o,
    output logic [24:0]  mem_req_addr32_o, // 32-byte block address (`adr[29:5]`, 1 GiB)
    output logic [255:0] mem_req_wdata_o,
    output logic [31:0]  mem_req_wstrb_o,  // Active-HIGH byte enables
    output logic         mem_req_is_dma_o,
    input  logic         mem_rsp_valid_i,
    input  logic [255:0] mem_rsp_rdata_i
);

  // =========================================================================
  // 1. BSRAM Arrays (32 Data + 1 Tag = 33 BSRAMs, Unreset Synchronous 1RW!)
  // =========================================================================
  // Tag entry: [15] = valid, [14] = dirty, [13:0] = tag (adr[29:16])
  logic [15:0] tag_mem [0:1023];
  logic [15:0] tag_rd_q;

  // 64 KiB Data RAM: 8192 x 64b split into 8 independent 8-bit byte-enable banks
  logic [7:0]  dat_b0  [0:8191];
  logic [7:0]  dat_b1  [0:8191];
  logic [7:0]  dat_b2  [0:8191];
  logic [7:0]  dat_b3  [0:8191];
  logic [7:0]  dat_b4  [0:8191];
  logic [7:0]  dat_b5  [0:8191];
  logic [7:0]  dat_b6  [0:8191];
  logic [7:0]  dat_b7  [0:8191];
  logic [63:0] dat_rd_q;

  // =========================================================================
  // 2. FSM & Registers
  // =========================================================================
  typedef enum logic [3:0] {
    ST_INIT       = 4'd0,  // 1024-cycle deterministic Tag BSRAM clear on POR
    ST_IDLE       = 4'd1,  // Ready for WB request or L2_FLUSH_WB
    ST_TAG_CHK    = 4'd2,  // Check tag_rd_q; 1-cycle read/write hit or launch miss
    ST_BYP_REQ    = 4'd3,  // L2_EN=0 uncached bypass: send 256b req to DDR3
    ST_BYP_WAIT   = 4'd4,  // Wait for uncached DDR3 response
    ST_EV_RD      = 4'd5,  // Read 4x64b words from L2 BSRAM into 256b evict buf
    ST_EV_REQ     = 4'd6,  // Issue 256b DDR3 write (beat 0 then beat 1)
    ST_EV_WAIT    = 4'd7,  // Wait for DDR3 write ack
    ST_FILL_REQ   = 4'd8,  // Issue 256b DDR3 read (beat 0 then beat 1)
    ST_FILL_WAIT  = 4'd9,  // Wait for 256b DDR3 read data
    ST_FILL_WR    = 4'd10, // Stream 4x64b words into L2 BSRAM (+ merge write miss!)
    ST_FLUSH_RD   = 4'd11, // Sweep tag_mem[flush_idx_q] during L2_FLUSH_WB
    ST_FLUSH_CHK  = 4'd12, // Check dirty bit; evict if dirty else clear & advance
    ST_HIT_LAT    = 4'd13  // Configurable realistic L2 hit latency wait (`l2_lat_cyc_i`)
  } l2_st_t;

  l2_st_t       st_q;

  // Latched upstream WB transaction
  logic         req_we_q;
  logic [29:3]  req_wadr_q;     // word address: [29:16]=tag, [15:6]=idx, [5:3]=word
  logic [63:0]  req_wdat_q;
  logic [7:0]   req_wsel_q;
  logic         req_dma_q;

  // Evict / Fill / Flush state
  logic         in_flush_q;
  logic [9:0]   sweep_idx_q;    // Used by ST_INIT and ST_FLUSH_*
  logic [13:0]  evict_tag_q;
  logic [9:0]   evict_idx_q;
  logic         half_q;         // 0 = lower 32B (words 0..3), 1 = upper 32B (words 4..7)
  logic [2:0]   beat_q;         // 0..4 sub-beat counter for BSRAM read/write
  logic [255:0] line_buf_q;     // 256b staging buffer for DDR3 burst fill/evict
  logic [63:0]  miss_rdata_q;   // Captured target 64b word during refill

  // Output response & PMU counters
  logic         ack_q;
  logic [63:0]  ack_dat_q;
  logic [3:0]   hit_lat_q;
  logic [63:0]  hit_dat_q;
  logic [63:0]  pmu_hits_q;
  logic [63:0]  pmu_misses_q;
  logic [63:0]  pmu_wb_q;
  logic [63:0]  pmu_word_txns_q;
  logic [63:0]  pmu_ddr_rd_bursts_q;
  logic [63:0]  pmu_ddr_wr_bursts_q;

  wire [13:0] req_tag_w  = req_wadr_q[29:16];
  wire [9:0]  req_idx_w  = req_wadr_q[15:6];
  wire [2:0]  req_word_w = req_wadr_q[5:3];

  wire        tag_valid_w = tag_rd_q[15];
  wire        tag_dirty_w = tag_rd_q[14];
  wire [13:0] tag_bits_w  = tag_rd_q[13:0];
  wire        tag_hit_w   = tag_valid_w && (tag_bits_w == req_tag_w);

  // =========================================================================
  // 3. Single-Port BSRAM Address & Write-Enable Muxes
  // =========================================================================
  logic        tag_we_c;
  logic [9:0]  tag_addr_c;
  logic [15:0] tag_wdat_c;

  logic [7:0]  dat_we_c;
  logic [12:0] dat_addr_c;
  logic [63:0] dat_wdat_c;

  wire         accept_wb_c = (st_q == ST_IDLE) && !l2_flush_wb_i && wb_cyc_i && wb_stb_i;

  always_comb begin : comb_bsram_ctrl
    logic [63:0] fill_word_v;
    logic [63:0] merged_v;

    tag_we_c   = 1'b0;
    tag_addr_c = req_idx_w;
    tag_wdat_c = 16'd0;

    dat_we_c   = 8'h00;
    dat_addr_c = {req_idx_w, req_word_w};
    dat_wdat_c = req_wdat_q;

    unique case (beat_q[1:0])
      2'd0:    fill_word_v = line_buf_q[63:0];
      2'd1:    fill_word_v = line_buf_q[127:64];
      2'd2:    fill_word_v = line_buf_q[191:128];
      default: fill_word_v = line_buf_q[255:192];
    endcase

    merged_v = fill_word_v;
    if (req_we_q && ({half_q, beat_q[1:0]} == req_word_w)) begin
      for (int b = 0; b < 8; b = b + 1) begin
        if (req_wsel_q[b]) merged_v[b*8 +: 8] = req_wdat_q[b*8 +: 8];
      end
    end

    unique case (st_q)
      ST_INIT: begin
        tag_we_c   = 1'b1;
        tag_addr_c = sweep_idx_q;
        tag_wdat_c = 16'd0;
      end

      ST_IDLE: begin
        if (l2_flush_wb_i) begin
          tag_addr_c = 10'd0;
        end else if (wb_cyc_i && wb_stb_i && l2_en_i) begin
          tag_addr_c = wb_adr_i[15:6];
          dat_addr_c = wb_adr_i[15:3];
        end
      end

      ST_TAG_CHK: begin
        tag_addr_c = req_idx_w;
        dat_addr_c = {req_idx_w, req_word_w};
        if (tag_hit_w && req_we_q) begin
          dat_we_c   = req_wsel_q;
          dat_wdat_c = req_wdat_q;
          tag_we_c   = 1'b1;
          tag_wdat_c = {1'b1, 1'b1, req_tag_w};
        end else if (!tag_hit_w && tag_valid_w && tag_dirty_w) begin
          // Prefetch word 0 of dirty victim line immediately!
          dat_addr_c = {req_idx_w, 3'd0};
        end
      end

      ST_EV_RD: begin
        // beat_q=0..3 reads words 0..3 (or 4..7); beat_q=0 captures word 0 from previous read!
        dat_addr_c = {evict_idx_q, half_q, beat_q[1:0] + 2'd1};
      end

      ST_EV_WAIT: begin
        // When beat 0 finishes, prefetch word 4 of upper half for beat 1!
        dat_addr_c = {evict_idx_q, 1'b1, 2'd0};
        if (mem_rsp_valid_i && half_q && in_flush_q) begin
          // Clear flushed dirty tag entry to invalid!
          tag_we_c   = 1'b1;
          tag_addr_c = evict_idx_q;
          tag_wdat_c = 16'd0;
        end
      end

      ST_FILL_WR: begin
        dat_we_c   = 8'hFF;
        dat_addr_c = {req_idx_w, half_q, beat_q[1:0]};
        dat_wdat_c = merged_v;
        if (half_q && (beat_q[1:0] == 2'd3)) begin
          tag_we_c   = 1'b1;
          tag_addr_c = req_idx_w;
          tag_wdat_c = {1'b1, req_we_q, req_tag_w};
        end
      end

      ST_FLUSH_RD: begin
        tag_addr_c = sweep_idx_q;
      end

      ST_FLUSH_CHK: begin
        tag_addr_c = sweep_idx_q;
        if (tag_valid_w && tag_dirty_w) begin
          // Prefetch word 0 of dirty line to write back!
          dat_addr_c = {sweep_idx_q, 3'd0};
        end else begin
          // Clean or invalid: clear tag to 0!
          tag_we_c   = 1'b1;
          tag_wdat_c = 16'd0;
        end
      end

      default: ;
    endcase
  end

  // Unreset synchronous 1RW BSRAM blocks (inferred cleanly as SP / SDPX9B!)
  always_ff @(posedge clk_i) begin : ff_bsram_tag
    if (tag_we_c) tag_mem[tag_addr_c] <= tag_wdat_c;
    tag_rd_q <= tag_mem[tag_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_dat
    if (dat_we_c[0]) dat_b0[dat_addr_c] <= dat_wdat_c[7:0];
    if (dat_we_c[1]) dat_b1[dat_addr_c] <= dat_wdat_c[15:8];
    if (dat_we_c[2]) dat_b2[dat_addr_c] <= dat_wdat_c[23:16];
    if (dat_we_c[3]) dat_b3[dat_addr_c] <= dat_wdat_c[31:24];
    if (dat_we_c[4]) dat_b4[dat_addr_c] <= dat_wdat_c[39:32];
    if (dat_we_c[5]) dat_b5[dat_addr_c] <= dat_wdat_c[47:40];
    if (dat_we_c[6]) dat_b6[dat_addr_c] <= dat_wdat_c[55:48];
    if (dat_we_c[7]) dat_b7[dat_addr_c] <= dat_wdat_c[63:56];
    dat_rd_q <= {
      dat_b7[dat_addr_c], dat_b6[dat_addr_c], dat_b5[dat_addr_c], dat_b4[dat_addr_c],
      dat_b3[dat_addr_c], dat_b2[dat_addr_c], dat_b1[dat_addr_c], dat_b0[dat_addr_c]
    };
  end

  // =========================================================================
  // 4. Main Cache Controller FSM
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_l2_fsm
    if (rst_i) begin
      st_q         <= ST_INIT;
      req_we_q     <= 1'b0;
      req_wadr_q   <= 27'd0;
      req_wdat_q   <= 64'd0;
      req_wsel_q   <= 8'd0;
      req_dma_q    <= 1'b0;
      in_flush_q   <= 1'b0;
      sweep_idx_q  <= 10'd0;
      evict_tag_q  <= 14'd0;
      evict_idx_q  <= 10'd0;
      half_q       <= 1'b0;
      beat_q       <= 3'd0;
      line_buf_q   <= 256'd0;
      miss_rdata_q <= 64'd0;
      ack_q        <= 1'b0;
      ack_dat_q    <= 64'd0;
      hit_lat_q    <= 4'd0;
      hit_dat_q    <= 64'd0;
      pmu_hits_q          <= 64'd0;
      pmu_misses_q        <= 64'd0;
      pmu_wb_q            <= 64'd0;
      pmu_word_txns_q     <= 64'd0;
      pmu_ddr_rd_bursts_q <= 64'd0;
      pmu_ddr_wr_bursts_q <= 64'd0;
    end else begin
      ack_q <= 1'b0;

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
          if (sweep_idx_q == 10'h3FF) begin
            sweep_idx_q <= 10'd0;
            st_q        <= ST_IDLE;
          end else begin
            sweep_idx_q <= sweep_idx_q + 10'd1;
          end
        end

        ST_IDLE: begin
          in_flush_q <= 1'b0;
          if (l2_flush_wb_i) begin
            in_flush_q  <= 1'b1;
            sweep_idx_q <= 10'd0;
            st_q        <= ST_FLUSH_RD;
          end else if (wb_cyc_i && wb_stb_i) begin
            req_we_q   <= wb_we_i;
            req_wadr_q <= wb_adr_i[29:3];
            req_wdat_q <= wb_dat_i;
            req_wsel_q <= wb_sel_i;
            req_dma_q  <= is_dma_i;
            if (l2_en_i) begin
              st_q <= ST_TAG_CHK;
            end else begin
              st_q <= ST_BYP_REQ;
            end
          end
        end

        ST_TAG_CHK: begin
          if (!l2_clear_ctrs_i) pmu_word_txns_q <= pmu_word_txns_q + 64'd1;
          if (tag_hit_w) begin
            // Count 1 demand hit per CPU access or L0-refill beat 0 (do NOT inflate by 7 trailing refill beats!)
            if (!l2_clear_ctrs_i && !req_dma_q) pmu_hits_q <= pmu_hits_q + 64'd1;
            if ((l2_lat_cyc_i == 4'd0) || req_dma_q) begin
              ack_q     <= 1'b1;
              ack_dat_q <= req_we_q ? 64'd0 : dat_rd_q;
              st_q      <= ST_IDLE;
            end else begin
              hit_dat_q <= req_we_q ? 64'd0 : dat_rd_q;
              hit_lat_q <= l2_lat_cyc_i - 4'd1;
              st_q      <= ST_HIT_LAT;
            end
          end else begin
            if (!l2_clear_ctrs_i) pmu_misses_q <= pmu_misses_q + 64'd1;
            half_q <= 1'b0;
            beat_q <= 3'd0;
            if (tag_valid_w && tag_dirty_w) begin
              // Evict dirty 64B line first (2 x 256b bursts to physical DDR3!)
              if (!l2_clear_ctrs_i) pmu_wb_q <= pmu_wb_q + 64'd1;
              evict_tag_q <= tag_bits_w;
              evict_idx_q <= req_idx_w;
              st_q        <= ST_EV_RD;
            end else begin
              // Clean/invalid victim -> refill 64B line directly!
              st_q <= ST_FILL_REQ;
            end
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
            ack_q     <= 1'b1;
            ack_dat_q <= req_we_q ? 64'd0 : mem_rsp_rdata_i[{req_wadr_q[4:3], 6'b000000} +: 64];
            st_q      <= ST_IDLE;
          end
        end

        // ---- Dirty 64B Line Eviction (2 x 256b DDR3 bursts) ----
        ST_EV_RD: begin
          // dat_rd_q already holds word `beat_q[1:0]` of current half!
          unique case (beat_q[1:0])
            2'd0:    line_buf_q[63:0]    <= dat_rd_q;
            2'd1:    line_buf_q[127:64]  <= dat_rd_q;
            2'd2:    line_buf_q[191:128] <= dat_rd_q;
            default: line_buf_q[255:192] <= dat_rd_q;
          endcase
          if (beat_q[1:0] == 2'd3) begin
            beat_q <= 3'd0;
            st_q   <= ST_EV_REQ;
          end else begin
            beat_q <= beat_q + 3'd1;
          end
        end

        ST_EV_REQ: begin
          if (mem_req_ready_i) begin
            st_q <= ST_EV_WAIT;
          end
        end

        ST_EV_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (!half_q) begin
              half_q <= 1'b1;
              beat_q <= 3'd0;
              st_q   <= ST_EV_RD;
            end else if (in_flush_q) begin
              // Dirty line flushed & cleared; continue flush sweep!
              if (sweep_idx_q == 10'h3FF) begin
                in_flush_q  <= 1'b0;
                sweep_idx_q <= 10'd0;
                st_q        <= ST_IDLE;
              end else begin
                sweep_idx_q <= sweep_idx_q + 10'd1;
                st_q        <= ST_FLUSH_RD;
              end
            end else begin
              // Eviction for miss done -> now refill requested 64B line!
              half_q <= 1'b0;
              beat_q <= 3'd0;
              st_q   <= ST_FILL_REQ;
            end
          end
        end

        // ---- 64B Line Refill (2 x 256b DDR3 bursts) ----
        ST_FILL_REQ: begin
          if (mem_req_ready_i) begin
            st_q <= ST_FILL_WAIT;
          end
        end

        ST_FILL_WAIT: begin
          if (mem_rsp_valid_i) begin
            line_buf_q <= mem_rsp_rdata_i;
            if (req_word_w[2] == half_q) begin
              miss_rdata_q <= mem_rsp_rdata_i[{req_word_w[1:0], 6'b000000} +: 64];
            end
            beat_q <= 3'd0;
            st_q   <= ST_FILL_WR;
          end
        end

        ST_FILL_WR: begin
          if (beat_q[1:0] == 2'd3) begin
            beat_q <= 3'd0;
            if (!half_q) begin
              half_q <= 1'b1;
              st_q   <= ST_FILL_REQ;
            end else begin
              ack_q     <= 1'b1;
              ack_dat_q <= req_we_q ? 64'd0 : miss_rdata_q;
              st_q      <= ST_IDLE;
            end
          end else begin
            beat_q <= beat_q + 3'd1;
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
            half_q      <= 1'b0;
            beat_q      <= 3'd0;
            st_q        <= ST_EV_RD;
          end else begin
            if (sweep_idx_q == 10'h3FF) begin
              in_flush_q  <= 1'b0;
              sweep_idx_q <= 10'd0;
              st_q        <= ST_IDLE;
            end else begin
              sweep_idx_q <= sweep_idx_q + 10'd1;
              st_q        <= ST_FLUSH_RD;
            end
          end
        end

        ST_HIT_LAT: begin
          if (hit_lat_q == 4'd0) begin
            ack_q     <= 1'b1;
            ack_dat_q <= hit_dat_q;
            st_q      <= ST_IDLE;
          end else begin
            hit_lat_q <= hit_lat_q - 4'd1;
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  // =========================================================================
  // 5. Downstream 256-bit Burst Master Drive & Upstream WB Outputs
  // =========================================================================
  always_comb begin : comb_mem_req
    mem_req_valid_o  = 1'b0;
    mem_req_we_o     = 1'b0;
    mem_req_addr32_o = {req_tag_w, req_idx_w, half_q};
    mem_req_wdata_o  = line_buf_q;
    mem_req_wstrb_o  = 32'hFFFF_FFFF;
    mem_req_is_dma_o = req_dma_q;

    if (st_q == ST_BYP_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = req_we_q;
      mem_req_addr32_o = req_wadr_q[29:5];
      mem_req_wdata_o  = {4{req_wdat_q}};
      mem_req_wstrb_o  = req_we_q ? ({24'd0, req_wsel_q} << {req_wadr_q[4:3], 3'b000}) : 32'd0;
    end else if (st_q == ST_EV_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = 1'b1;
      mem_req_addr32_o = {evict_tag_q, evict_idx_q, half_q};
      mem_req_wdata_o  = line_buf_q;
      mem_req_wstrb_o  = 32'hFFFF_FFFF;
      mem_req_is_dma_o = 1'b0;
    end else if (st_q == ST_FILL_REQ) begin
      mem_req_valid_o  = 1'b1;
      mem_req_we_o     = 1'b0;
      mem_req_addr32_o = {req_tag_w, req_idx_w, half_q};
      mem_req_wdata_o  = 256'd0;
      mem_req_wstrb_o  = 32'd0;
    end
  end

  assign wb_stall_o      = (st_q != ST_IDLE) || l2_flush_wb_i;
  assign wb_ack_o        = ack_q;
  assign wb_err_o        = 1'b0;
  assign wb_dat_o        = ack_dat_q;
  assign l2_busy_o       = (st_q != ST_IDLE);
  assign pmu_hits_o          = pmu_hits_q;
  assign pmu_misses_o        = pmu_misses_q;
  assign pmu_wb_evicts_o     = pmu_wb_q;
  assign pmu_word_txns_o     = pmu_word_txns_q;
  assign pmu_ddr_rd_bursts_o = pmu_ddr_rd_bursts_q;
  assign pmu_ddr_wr_bursts_o = pmu_ddr_wr_bursts_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_l2_ok_w = &{1'b0, accept_wb_c, wb_adr_i[2:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_l2_cache_64k

`default_nettype wire
`endif // TANG_L2_CACHE_64K_SV_
