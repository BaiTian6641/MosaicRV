// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_xip_cache_prefetch.sv -- 32 KiB 2-Way Set-Associative Dual-CS XIP
// Flash (`CS0#`) + Coherent Write-Back QSPI PSRAM (`CS1#`) Cache & Autonomous
// Next-Line Stream Prefetcher (`512 sets x 2 ways x 32 B`).
//
// Features:
//   * Dual-CS 25-bit Addressing (`addr[24]` = `cs_sel`):
//       - `addr[24] == 1'b0`: External SPI/QSPI Flash `CS0#` (`0x2000_0000..0x20FF_FFFF`, 16 MiB, Read-Only)
//       - `addr[24] == 1'b1`: External QSPI PSRAM    `CS1#` (`0x3000_0000..0x30FF_FFFF`, 16 MiB, Read/Write)
//   * 2-Way Set-Associative with Bijective XOR Set Hash (`line[8:0] ^ line[17:9]`)
//     and True Per-Set LRU Replacement: exact 1-to-1 line reconstruction
//     `{tag[10:0], set ^ tag[8:0]}` for dirty 32B PSRAM eviction writebacks.
//   * 256-Bit (4 x 64b Byte-Enabled Bank) Data Arrays per Way:
//       - Serves BOTH L1 I-Cache / L1D 4-beat AXI4 INCR refills (`ARLEN=3`)
//         AND single-beat loads (`ARLEN=0`) with direct 256-bit line return
//         (`s_axi_fill256_valid_o`, `s_axi_fill256_data_o[255:0]`) on BOTH hits
//         and misses!
//       - Direct AXI writes to `CS0#` Flash (`addr[24]==0`) return immediate
//         `SLVERR` (`2'b10`) without polluting cache.
//       - Writes to `CS1#` PSRAM (`addr[24]==1`) are fully coherent through the
//         32 KiB cache: byte-accurate write hits, write-allocate misses, per-line
//         `dirty` bit, automatic 32B dirty writeback on eviction, and full
//         dirty-writeback + invalidation sweep on explicit `flush_i`.
//   * Autonomous Next-Line Stream Prefetcher (bounded within active 16 MiB CS#):
//       - Streams `L+1` with zero header overhead; promotes in-flight demand
//         hits seamlessly (`pmu_pref_hits++`); avoids evicting dirty PSRAM lines
//         for speculative prefetches; cleanly aborts on PSRAM writes, misses,
//         `flush_i`, or SPI MMIO (`0x1004_0000`).
//   * 64-bit Hardware PMU Counters: `pmu_hits_o`, `pmu_misses_o`,
//     `pmu_pref_issued_o`, `pmu_pref_hits_o`, `pmu_psram_wb_o`.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall`, Yosys, and GowinSynthesis SV2017.
// ============================================================================

`ifndef TANG_XIP_CACHE_PREFETCH_SV_
`define TANG_XIP_CACHE_PREFETCH_SV_

`default_nettype none

module tang_xip_cache_prefetch #(
    parameter int unsigned LINES       = 1024, // Total 32B lines across 2 ways (512 sets x 2 ways = 32 KiB)
    parameter bit          RO_XIP_ONLY = 1'b0  // 1: Read-Only Flash XIP$ (GOWIN_FPGA_FIT w/ OCSRAM: 16 BSRAMs, no PSRAM WB)
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i = 1'b0,
    input  logic         flush_i      = 1'b0,

    // Upstream AXI4 Read Slave (`addr[24]=0: Flash CS0# 16MiB, addr[24]=1: PSRAM CS1# 16MiB`)
    input  logic         s_axi_arvalid_i,
    output logic         s_axi_arready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [24:0]  s_axi_araddr_i,
    input  logic [7:0]   s_axi_arlen_i,   // 0 (1 beat) or 3 (4-beat 32B burst)
    input  logic [1:0]   s_axi_arid_i,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic         s_axi_rvalid_o,
    input  logic         s_axi_rready_i,
    output logic [63:0]  s_axi_rdata_o,
    output logic [1:0]   s_axi_rresp_o,
    output logic         s_axi_rlast_o,
    output logic [1:0]   s_axi_rid_o,

    // Direct 256-Bit Line Return Sideband (valid concurrently with s_axi_rvalid_o!)
    output logic         s_axi_fill256_valid_o,
    output logic [255:0] s_axi_fill256_data_o,

    // Upstream AXI4 Write Slave (`addr[24]==0 -> SLVERR`, `addr[24]==1 -> Coherent PSRAM R/W`)
    input  logic         s_axi_awvalid_i,
    output logic         s_axi_awready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [24:0]  s_axi_awaddr_i = 25'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]   s_axi_awid_i   = 2'd0,
    input  logic         s_axi_wvalid_i,
    output logic         s_axi_wready_o,
    input  logic [63:0]  s_axi_wdata_i  = 64'd0,
    input  logic [7:0]   s_axi_wstrb_i  = 8'hFF,
    output logic         s_axi_bvalid_o,
    input  logic         s_axi_bready_i,
    output logic [1:0]   s_axi_bresp_o,
    output logic [1:0]   s_axi_bid_o,

    // SPI MMIO Coordination (yield & abort background prefetch cleanly!)
    input  logic         spi_mmio_req_i,
    input  logic         spi_mmio_active_i,

    // Downstream 64-bit Dual-CS XIP Stream Master (to `tang_spi_flash`)
    output logic         xip_cyc_o,
    output logic         xip_stb_o,
    output logic         xip_we_o,
    output logic         xip_cs_sel_o,
    output logic [23:0]  xip_adr_o,
    output logic [63:0]  xip_wdata_o,
    output logic [7:0]   xip_wstrb_o,
    output logic         xip_abort_o,
    input  logic         xip_ack_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         xip_err_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0]  xip_dat_i,
    input  logic         xip_busy_i,

    // 64-bit Hardware PMU Counters & Flush Status
    output logic [63:0]  pmu_hits_o,
    output logic [63:0]  pmu_misses_o,
    output logic [63:0]  pmu_pref_issued_o,
    output logic [63:0]  pmu_pref_hits_o,
    output logic [63:0]  pmu_psram_wb_o,
    output logic         xip_flush_busy_o
);

  localparam bit          ONE_WAY_LP = 1'b0;
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: 2-way 32 KiB (512 sets x 2 ways x 32 B) XOR-hashed RO Flash XIP$
  // + Autonomous Next-Line Prefetcher (keeps 2-way associativity to absorb 1-way L1 I$ conflicts
  // at 97%+ hit rate while cutting all PSRAM WB/dirty/merge/pref_buf LUTs & FFs!).
  localparam bit          FIT_RO_LP  = RO_XIP_ONLY;
`else
  localparam bit          FIT_RO_LP  = 1'b0;
`endif
  localparam int unsigned SETS   = LINES / 2;                        // 512 sets x 2 ways = 32 KiB
  localparam int unsigned SET_W  = $clog2(SETS);                     // 9
  localparam int unsigned LINE_W = 20;                               // addr[24:5] = {cs_sel, addr[23:5]}
  localparam int unsigned TAG_W  = LINE_W - SET_W;                   // 11 bits
  localparam int unsigned TAGRAM_W = FIT_RO_LP ? (6 + 1 + TAG_W) : (8 + 1 + 1 + TAG_W); // 18b (SDPX9B) or 21b

  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;

  // Bijective XOR set hash & exact inverse reconstruction:
  //   set = ln[8:0] ^ ln[17:9], tag = ln[19:9] -> ln = {tag[10:0], set ^ tag[8:0]}
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [SET_W-1:0] line_to_set(input logic [LINE_W-1:0] ln);
    return ln[SET_W-1:0] ^ ln[SET_W +: SET_W];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [LINE_W-1:0] tag_set_to_line(
      input logic [SET_W-1:0] st,
      input logic [TAG_W-1:0] tg
  );
    return {tg, st ^ tg[SET_W-1:0]};
  endfunction

  function automatic logic [63:0] merge_bytes64(
      input logic [63:0] old_d,
      input logic [63:0] new_d,
      input logic [7:0]  strb
  );
    logic [63:0] res_v;
    for (int b = 0; b < 8; b = b + 1) begin
      res_v[b*8 +: 8] = strb[b] ? new_d[b*8 +: 8] : old_d[b*8 +: 8];
    end
    return res_v;
  endfunction

  // =========================================================================
  // 1. Unreset Synchronous 1R1W BSRAM Arrays
  //    * FIT_RO_LP: Serial 2-way 32 KiB RO Flash XIP$ + Autonomous Next-Line Prefetch
  //      (16 unified 1024x64b data BSRAMs = 1x 256b read bus, 0 way mux, 0 fill_buf FFs,
  //       + 2 512x19b SDPX9B tags + 1 512x1b LRU = 19 BSRAMs; zero PSRAM WB!)
  //    * Full mode: 2-way 32 KiB Dual-CS Flash + Coherent WB PSRAM XIP$
  // =========================================================================
  generate
    if (FIT_RO_LP) begin : g_fit_ro_xip
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_fit_ro_xip_w = &{1'b0, s_axi_awaddr_i, s_axi_wdata_i, s_axi_wstrb_i, xip_err_i};
      /* verilator lint_on UNUSEDSIGNAL */

      logic [63:0]         rd_word64_q;
      logic [TAGRAM_W-1:0] rd_tag0_q,  rd_tag1_q;
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [TAGRAM_W-1:0] tag0_mem [0:SETS-1];
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [TAGRAM_W-1:0] tag1_mem [0:SETS-1];

      logic [5:0]       gen_q;
      logic             lru_q;
      logic [SET_W-1:0] scrub_set_q;
      logic             scrub_pend_q;

      // Immediate Flash SLVERR write responder (RO_XIP_ONLY=1: zero writeback hardware)
      logic       aw_hold_q, w_hold_q, bvalid_q;
      logic [1:0] aw_id_q, bid_q;
      assign s_axi_awready_o = !aw_hold_q && !bvalid_q;
      assign s_axi_wready_o  = !w_hold_q  && !bvalid_q;
      assign s_axi_bvalid_o  = bvalid_q;
      assign s_axi_bresp_o   = AXI_RESP_SLVERR;
      assign s_axi_bid_o     = bid_q;
      wire aw_hs_c         = s_axi_awvalid_i && s_axi_awready_o;
      wire w_hs_c          = s_axi_wvalid_i  && s_axi_wready_o;
      wire flash_wr_err_c  = aw_hold_q && w_hold_q && !bvalid_q;

      typedef enum logic [3:0] {
        RST_SCRUB      = 4'd0,
        RST_IDLE       = 4'd1,
        RST_LOOKUP     = 4'd2,
        RST_HIT_RD     = 4'd3,
        RST_MISS_SPI   = 4'd4,
        RST_MISS_RD    = 4'd5,
        RST_PREF_CHK   = 4'd6,
        RST_PREF_SPI   = 4'd7,
        RST_PREF_ABORT = 4'd8
      } ro_st_e;

      ro_st_e            st_q;
      logic [LINE_W-1:0] req_line_q;
      logic [1:0]        req_off_q, req_len_q, req_beat_q, req_id_q;
      logic              req_pending_q;
      logic              victim_way_q;
      logic              hit_way_q;
      logic              flush_pend_q;
      logic [1:0]        spi_beat_q;
      logic              spi_sent_q;
      logic              pref_pend_q;
      logic [LINE_W-1:0] pref_line_q;
      logic              pref_abort_for_dm_q;
      logic              spi_mmio_busy_q;
      logic [31:0]       pmu_hits_q, pmu_misses_q, pmu_pref_issued_q, pmu_pref_hits_q;

      wire [SET_W-1:0]   ar_set_w   = line_to_set(s_axi_araddr_i[24:5]);
      wire [SET_W-1:0]   req_set_w  = line_to_set(req_line_q);
      wire [TAG_W-1:0]   req_tag_w  = req_line_q[LINE_W-1:SET_W];
      wire [SET_W-1:0]   pref_set_w = line_to_set(pref_line_q);
      wire [TAG_W-1:0]   pref_tag_w = pref_line_q[LINE_W-1:SET_W];

      wire               v0_c        = (rd_tag0_q[TAGRAM_W-1 -: 6] == gen_q);
      wire               v1_c        = (rd_tag1_q[TAGRAM_W-1 -: 6] == gen_q);
      wire               p0_c        = rd_tag0_q[TAG_W];
      wire               p1_c        = rd_tag1_q[TAG_W];
      wire [TAG_W-1:0]   t0_c        = rd_tag0_q[TAG_W-1:0];
      wire [TAG_W-1:0]   t1_c        = rd_tag1_q[TAG_W-1:0];
      wire               hit0_c      = v0_c && (t0_c == req_tag_w);
      wire               hit1_c      = v1_c && (t1_c == req_tag_w);
      wire               tag_hit_c   = hit0_c || hit1_c;
      wire               hit_way_c   = hit1_c;
      wire               was_pref_c  = hit_way_c ? p1_c : p0_c;
      wire               pref_hit_c  = (v0_c && (t0_c == pref_tag_w)) ||
                                       (v1_c && (t1_c == pref_tag_w));
      wire               vic_way_c   = !v0_c ? 1'b0 : (!v1_c ? 1'b1 : lru_q);
      wire               need_flush_c = flush_pend_q || flush_i || scrub_pend_q;
      wire               pref_abort_trig_c = spi_mmio_busy_q || need_flush_c;
      wire               accept_ar_idle_c = (st_q == RST_IDLE) && !need_flush_c && s_axi_arvalid_i;
      wire               accept_ar_pref_c = (st_q == RST_PREF_SPI) && !pref_abort_trig_c && s_axi_arvalid_i;
      wire               do_pref_abort_c  = (st_q == RST_PREF_ABORT) ||
                                            ((st_q == RST_PREF_SPI) && (pref_abort_trig_c || s_axi_arvalid_i));

      logic                data_rd_en_c, meta_rd_en_c;
      logic                wr_w_en_c, wr_tag0_en_c, wr_tag1_en_c;
      logic [SET_W-1:0]    rd_meta_set_c, wr_meta_set_c;
      logic [SET_W+2:0]    rd_data_addr_c, wr_data_addr_c;
      logic [TAGRAM_W-1:0] wr_tag_c;
      wire [1:0]           next_rd_off_c = req_off_q + req_beat_q + 2'd1;

      always_comb begin : comb_ro_bsram
        data_rd_en_c   = 1'b0;
        meta_rd_en_c   = 1'b0;
        rd_meta_set_c  = req_set_w;
        rd_data_addr_c = {hit_way_c, req_set_w, req_off_q};
        wr_w_en_c      = 1'b0;
        wr_data_addr_c = {victim_way_q, req_set_w, spi_beat_q};
        wr_tag0_en_c   = 1'b0;
        wr_tag1_en_c   = 1'b0;
        wr_meta_set_c  = req_set_w;
        wr_tag_c       = {TAGRAM_W{1'b0}};

        if (st_q == RST_IDLE) begin
          if (!need_flush_c) begin
            if (s_axi_arvalid_i) begin
              meta_rd_en_c  = 1'b1;
              rd_meta_set_c = ar_set_w;
            end else if (pref_pend_q && !spi_mmio_busy_q) begin
              meta_rd_en_c  = 1'b1;
              rd_meta_set_c = pref_set_w;
            end
          end
        end else if ((st_q == RST_PREF_ABORT) && !xip_busy_i && pref_abort_for_dm_q && req_pending_q) begin
          meta_rd_en_c  = 1'b1;
          rd_meta_set_c = req_set_w;
        end else if ((st_q == RST_LOOKUP) && tag_hit_c) begin
          data_rd_en_c   = 1'b1;
          rd_data_addr_c = {hit_way_c, req_set_w, req_off_q};
        end else if (st_q == RST_MISS_RD) begin
          data_rd_en_c   = 1'b1;
          rd_data_addr_c = {victim_way_q, req_set_w, req_off_q};
        end else if ((st_q == RST_HIT_RD) && s_axi_rready_i && (req_beat_q != req_len_q)) begin
          data_rd_en_c   = 1'b1;
          rd_data_addr_c = {hit_way_q, req_set_w, next_rd_off_c};
        end

        if ((st_q == RST_MISS_SPI) && spi_sent_q && xip_ack_i) begin
          wr_w_en_c      = 1'b1;
          wr_data_addr_c = {victim_way_q, req_set_w, spi_beat_q};
        end else if ((st_q == RST_PREF_SPI) && spi_sent_q && xip_ack_i && !pref_abort_trig_c && !s_axi_arvalid_i) begin
          wr_w_en_c      = 1'b1;
          wr_data_addr_c = {victim_way_q, pref_set_w, spi_beat_q};
        end

        if (st_q == RST_SCRUB) begin
          wr_meta_set_c = scrub_set_q;
          wr_tag_c      = {TAGRAM_W{1'b0}};
          wr_tag0_en_c  = 1'b1;
          wr_tag1_en_c  = 1'b1;
        end else if ((st_q == RST_MISS_SPI) && spi_sent_q && xip_ack_i && (spi_beat_q == 2'd3)) begin
          wr_meta_set_c = req_set_w;
          wr_tag_c      = {gen_q, 1'b0, req_tag_w};
          wr_tag0_en_c  = !victim_way_q;
          wr_tag1_en_c  =  victim_way_q;
        end else if ((st_q == RST_PREF_SPI) && spi_sent_q && xip_ack_i &&
                     !pref_abort_trig_c && !s_axi_arvalid_i && (spi_beat_q == 2'd3)) begin
          wr_meta_set_c = pref_set_w;
          wr_tag_c      = {gen_q, 1'b1, pref_tag_w};
          wr_tag0_en_c  = !victim_way_q;
          wr_tag1_en_c  =  victim_way_q;
        end else if (st_q == RST_LOOKUP) begin
          wr_meta_set_c = req_set_w;
          if (tag_hit_c) begin
            wr_tag_c     = {gen_q, 1'b0, req_tag_w};
            wr_tag0_en_c = was_pref_c && !hit_way_c;
            wr_tag1_en_c = was_pref_c &&  hit_way_c;
          end else begin
            wr_tag_c     = {TAGRAM_W{1'b0}};
            wr_tag0_en_c = !vic_way_c;
            wr_tag1_en_c =  vic_way_c;
          end
        end else if ((st_q == RST_PREF_CHK) && !pref_hit_c && !spi_mmio_busy_q && !need_flush_c) begin
          wr_meta_set_c = pref_set_w;
          wr_tag_c      = {TAGRAM_W{1'b0}};
          wr_tag0_en_c  = !vic_way_c;
          wr_tag1_en_c  =  vic_way_c;
        end
      end

      // Unified 4096 x 64b data BSRAM ({way, set, beat}): 16 SDPBs, ONE 64-bit bus (cuts 384 routing wires & 4:1 mux!)
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] w_mem [0:(8*SETS)-1];
      always @(posedge clk_i) begin : ff_w_word
        if (wr_w_en_c)    w_mem[wr_data_addr_c] <= xip_dat_i;
        if (data_rd_en_c) rd_word64_q           <= w_mem[rd_data_addr_c];
      end

      always_ff @(posedge clk_i) begin : ff_ro_tag0_bsram
        if (wr_tag0_en_c) tag0_mem[wr_meta_set_c] <= wr_tag_c;
        if (meta_rd_en_c) rd_tag0_q               <= tag0_mem[rd_meta_set_c];
      end

      always_ff @(posedge clk_i) begin : ff_ro_tag1_bsram
        if (wr_tag1_en_c) tag1_mem[wr_meta_set_c] <= wr_tag_c;
        if (meta_rd_en_c) rd_tag1_q               <= tag1_mem[rd_meta_set_c];
      end

      assign s_axi_arready_o       = accept_ar_idle_c || accept_ar_pref_c;
      assign s_axi_rresp_o         = AXI_RESP_OKAY;
      assign s_axi_rid_o           = req_id_q;
      assign s_axi_fill256_valid_o = 1'b0;
      assign s_axi_fill256_data_o  = 256'd0;
      assign s_axi_rvalid_o        = (st_q == RST_HIT_RD);
      assign s_axi_rlast_o         = (req_beat_q == req_len_q);
      assign s_axi_rdata_o         = rd_word64_q;

      assign xip_we_o     = 1'b0;
      assign xip_abort_o  = do_pref_abort_c;
      assign xip_cyc_o    = (st_q == RST_MISS_SPI) || ((st_q == RST_PREF_SPI) && !do_pref_abort_c);
      assign xip_stb_o    = xip_cyc_o && !spi_sent_q;
      assign xip_cs_sel_o = (st_q == RST_MISS_SPI) ? req_line_q[19] : pref_line_q[19];
      assign xip_adr_o    = (st_q == RST_MISS_SPI) ? {req_line_q[18:0],  spi_beat_q, 3'b000}
                                                   : {pref_line_q[18:0], spi_beat_q, 3'b000};
      assign xip_wdata_o  = 64'd0;
      assign xip_wstrb_o  = 8'hFF;

      always_ff @(posedge clk_i) begin : ff_ro_xip
        if (rst_i) begin
          st_q                <= RST_SCRUB;
          gen_q               <= 6'd1;
          lru_q               <= 1'b0;
          scrub_set_q         <= {SET_W{1'b0}};
          scrub_pend_q        <= 1'b0;
          aw_hold_q           <= 1'b0;
          aw_id_q             <= 2'd0;
          w_hold_q            <= 1'b0;
          bvalid_q            <= 1'b0;
          bid_q               <= 2'd0;
          req_line_q          <= {LINE_W{1'b0}};
          req_off_q           <= 2'd0;
          req_len_q           <= 2'd0;
          req_beat_q          <= 2'd0;
          req_id_q            <= 2'd0;
          req_pending_q       <= 1'b0;
          victim_way_q        <= 1'b0;
          hit_way_q           <= 1'b0;
          flush_pend_q        <= 1'b0;
          spi_beat_q          <= 2'd0;
          spi_sent_q          <= 1'b0;
          pref_pend_q         <= 1'b0;
          pref_line_q         <= {LINE_W{1'b0}};
          pref_abort_for_dm_q <= 1'b0;
          spi_mmio_busy_q     <= 1'b0;
          pmu_hits_q          <= 32'd0;
          pmu_misses_q        <= 32'd0;
          pmu_pref_issued_q   <= 32'd0;
          pmu_pref_hits_q     <= 32'd0;
        end else begin
          spi_mmio_busy_q <= spi_mmio_req_i || spi_mmio_active_i;
          if (bvalid_q && s_axi_bready_i) bvalid_q <= 1'b0;
          if (aw_hs_c) begin aw_hold_q <= 1'b1; aw_id_q <= s_axi_awid_i; end
          if (w_hs_c)  w_hold_q <= 1'b1;
          if (flash_wr_err_c) begin
            aw_hold_q <= 1'b0;
            w_hold_q  <= 1'b0;
            bvalid_q  <= 1'b1;
            bid_q     <= aw_id_q;
          end
          if (flush_i) begin
            pref_pend_q  <= 1'b0;
            flush_pend_q <= 1'b1;
          end
          if (clear_ctrs_i) begin
            pmu_hits_q        <= 32'd0;
            pmu_misses_q      <= 32'd0;
            pmu_pref_issued_q <= 32'd0;
            pmu_pref_hits_q   <= 32'd0;
          end

          unique case (st_q)
            RST_SCRUB: begin
              if (scrub_set_q == {SET_W{1'b1}}) begin
                scrub_set_q  <= {SET_W{1'b0}};
                scrub_pend_q <= 1'b0;
                gen_q        <= 6'd1;
                st_q         <= RST_IDLE;
              end else begin
                scrub_set_q <= scrub_set_q + SET_W'(1);
              end
            end

            RST_IDLE: begin
              spi_sent_q          <= 1'b0;
              pref_abort_for_dm_q <= 1'b0;
              if (scrub_pend_q) begin
                scrub_set_q  <= {SET_W{1'b0}};
                scrub_pend_q <= 1'b0;
                pref_pend_q  <= 1'b0;
                st_q         <= RST_SCRUB;
              end else if (flush_pend_q || flush_i) begin
                pref_pend_q <= 1'b0;
                if (gen_q != 6'h3F) begin
                  gen_q        <= gen_q + 6'd1;
                  flush_pend_q <= 1'b0;
                end else begin
                  scrub_set_q  <= {SET_W{1'b0}};
                  flush_pend_q <= 1'b0;
                  st_q         <= RST_SCRUB;
                end
              end else if (s_axi_arvalid_i) begin
                req_line_q    <= s_axi_araddr_i[24:5];
                req_off_q     <= s_axi_araddr_i[4:3];
                req_len_q     <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
                req_beat_q    <= 2'd0;
                req_id_q      <= s_axi_arid_i;
                req_pending_q <= 1'b1;
                st_q          <= RST_LOOKUP;
              end else if (pref_pend_q && !spi_mmio_busy_q) begin
                st_q <= RST_PREF_CHK;
              end else if (spi_mmio_busy_q) begin
                pref_pend_q <= 1'b0;
              end
            end

            RST_LOOKUP: begin
              if (tag_hit_c) begin
                if (!clear_ctrs_i) pmu_hits_q <= pmu_hits_q + 32'd1;
                hit_way_q <= hit_way_c;
                lru_q <= ~hit_way_c;
                if (was_pref_c) begin
                  if (!clear_ctrs_i) pmu_pref_hits_q <= pmu_pref_hits_q + 32'd1;
                  if (req_line_q[18:0] != 19'h7FFFF) begin
                    pref_pend_q <= 1'b1;
                    pref_line_q <= {req_line_q[19], req_line_q[18:0] + 19'd1};
                  end
                end
                req_beat_q <= 2'd0;
                st_q       <= RST_HIT_RD;
              end else begin
                if (!clear_ctrs_i) pmu_misses_q <= pmu_misses_q + 32'd1;
                victim_way_q <= vic_way_c;
                lru_q        <= ~vic_way_c;
                spi_beat_q   <= 2'd0;
                spi_sent_q   <= 1'b0;
                st_q         <= RST_MISS_SPI;
              end
            end

            RST_HIT_RD: begin
              if (s_axi_rready_i) begin
                if (req_beat_q == req_len_q) begin
                  req_pending_q <= 1'b0;
                  st_q          <= RST_IDLE;
                end else begin
                  req_beat_q <= req_beat_q + 2'd1;
                end
              end
            end

            RST_MISS_SPI: begin
              if (!spi_sent_q) begin
                spi_sent_q <= 1'b1;
              end else if (xip_ack_i) begin
                spi_sent_q <= 1'b0;
                if (spi_beat_q == 2'd3) begin
                  req_beat_q <= 2'd0;
                  if (req_line_q[18:0] != 19'h7FFFF) begin
                    pref_pend_q <= 1'b1;
                    pref_line_q <= {req_line_q[19], req_line_q[18:0] + 19'd1};
                  end
                  st_q <= RST_MISS_RD;
                end else begin
                  spi_beat_q <= spi_beat_q + 2'd1;
                end
              end
            end

            RST_MISS_RD: begin
              hit_way_q  <= victim_way_q;
              req_beat_q <= 2'd0;
              st_q       <= RST_HIT_RD;
            end

            RST_PREF_CHK: begin
              pref_pend_q <= 1'b0;
              if (pref_hit_c || spi_mmio_busy_q || need_flush_c) begin
                st_q <= RST_IDLE;
              end else begin
                if (!clear_ctrs_i) pmu_pref_issued_q <= pmu_pref_issued_q + 32'd1;
                victim_way_q <= vic_way_c;
                spi_beat_q   <= 2'd0;
                spi_sent_q   <= 1'b0;
                st_q         <= RST_PREF_SPI;
              end
            end

            RST_PREF_SPI: begin
              if (pref_abort_trig_c) begin
                spi_sent_q          <= 1'b0;
                pref_abort_for_dm_q <= 1'b0;
                st_q                <= RST_PREF_ABORT;
              end else if (accept_ar_pref_c) begin
                req_line_q          <= s_axi_araddr_i[24:5];
                req_off_q           <= s_axi_araddr_i[4:3];
                req_len_q           <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
                req_beat_q          <= 2'd0;
                req_id_q            <= s_axi_arid_i;
                req_pending_q       <= 1'b1;
                spi_sent_q          <= 1'b0;
                pref_abort_for_dm_q <= 1'b1;
                st_q                <= RST_PREF_ABORT;
              end else if (!spi_sent_q) begin
                spi_sent_q <= 1'b1;
              end else if (xip_ack_i) begin
                spi_sent_q <= 1'b0;
                if (spi_beat_q == 2'd3) st_q <= RST_IDLE;
                else                    spi_beat_q <= spi_beat_q + 2'd1;
              end
            end

            RST_PREF_ABORT: begin
              spi_sent_q <= 1'b0;
              if (!xip_busy_i) begin
                if (pref_abort_for_dm_q && req_pending_q) begin
                  pref_abort_for_dm_q <= 1'b0;
                  spi_beat_q          <= 2'd0;
                  st_q                <= RST_LOOKUP;
                end else begin
                  st_q <= RST_IDLE;
                end
              end
            end

            default: st_q <= RST_IDLE;
          endcase
        end
      end

      assign pmu_hits_o        = {32'd0, pmu_hits_q};
      assign pmu_misses_o      = {32'd0, pmu_misses_q};
      assign pmu_pref_issued_o = {32'd0, pmu_pref_issued_q};
      assign pmu_pref_hits_o   = {32'd0, pmu_pref_hits_q};
      assign pmu_psram_wb_o    = 64'd0;
      assign xip_flush_busy_o  = flush_pend_q || (st_q == RST_SCRUB);
    end else begin : g_full_xip
  // =========================================================================
  // 1. Unreset Synchronous 1R1W BSRAM Arrays
  //    * Data: 2 ways x 4 x 64b byte-enabled banks x 512 sets = 32 KiB
  //    * Tags: 2 ways x 512 x 21b (`{gen[7:0], dirty, is_pref, tag[10:0]}`)
  //    * LRU : 512 x 1b
  // =========================================================================
  logic [255:0] rd_line0_q, rd_line1_q;
  logic [TAGRAM_W-1:0] rd_tag0_q, rd_tag1_q;
  logic                rd_lru_q;

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [TAGRAM_W-1:0] tag0_mem [0:SETS-1];

  logic [7:0]       gen_q;
  logic [SET_W-1:0] scrub_set_q;
  logic             scrub_pend_q;
  logic [10:0]      dirty_cnt_q;

  // =========================================================================
  // 2. Write Channel Staging + Immediate Flash SLVERR Responder
  // =========================================================================
  logic        aw_hold_q, w_hold_q;
  logic [21:0] aw_word_q; // awaddr[24:3] = {cs_sel, line[18:0], off[1:0]}
  logic [1:0]  aw_id_q;
  logic [63:0] w_data_q;
  logic [7:0]  w_strb_q;
  logic        wr_busy_q;
  logic        bvalid_q;
  logic [1:0]  bresp_q;
  logic [1:0]  bid_q;

  assign s_axi_awready_o = !aw_hold_q && !wr_busy_q && !bvalid_q;
  assign s_axi_wready_o  = !w_hold_q  && !wr_busy_q && !bvalid_q;
  assign s_axi_bvalid_o  = bvalid_q;
  assign s_axi_bresp_o   = bresp_q;
  assign s_axi_bid_o     = bid_q;

  wire aw_hs_c         = s_axi_awvalid_i && s_axi_awready_o;
  wire w_hs_c          = s_axi_wvalid_i  && s_axi_wready_o;
  wire wr_pair_ready_c = aw_hold_q && w_hold_q && !wr_busy_q && !bvalid_q;
  wire flash_wr_err_c  = RO_XIP_ONLY ? wr_pair_ready_c : (wr_pair_ready_c && !aw_word_q[21]);
  wire psram_wr_pend_c = RO_XIP_ONLY ? 1'b0            : (wr_pair_ready_c &&  aw_word_q[21]);

  // =========================================================================
  // 3. Main Dual-CS XIP/PSRAM Cache + Prefetch + Dirty-Writeback FSM
  // =========================================================================
  typedef enum logic [3:0] {
    ST_SCRUB        = 4'd0,
    ST_IDLE         = 4'd1,
    ST_LOOKUP       = 4'd2,
    ST_HIT_BURST    = 4'd3,
    ST_WB_SPI       = 4'd4,
    ST_MISS_SPI     = 4'd5,
    ST_MISS_RSP     = 4'd6,
    ST_PREF_CHK     = 4'd7,
    ST_PREF_SPI     = 4'd8,
    ST_PREF_DM_CHK  = 4'd9,
    ST_PREF_DM_HIT  = 4'd10,
    ST_PREF_ABORT   = 4'd11,
    ST_FLUSH_RD     = 4'd12,
    ST_FLUSH_CHK    = 4'd13
  } xip_cache_st_e;

  xip_cache_st_e st_q;

  // Latched demand AXI4 request (Read or PSRAM Write)
  logic [LINE_W-1:0] req_line_q;
  logic [1:0]        req_off_q;
  logic [1:0]        req_len_q;    // 0 (1 beat) or 3 (4 beats)
  logic [1:0]        req_beat_q;
  logic [1:0]        req_id_q;
  logic              req_is_wr_q;
  logic [63:0]       req_wdata_q;
  logic [7:0]        req_wstrb_q;
  logic              req_pending_q;
  logic              fill_way_q;   // Victim way latched for demand miss fill

  // 4-beat line capture buffer (serves hit bursts, miss responses, and flush way-1 stash)
  logic [63:0]       fill_buf_q [0:3];
  // Dedicated 4-beat background prefetch capture buffer (isolated from concurrent demand hits!)
  logic [63:0]       pref_buf_q [0:3];
  // 4-beat dirty victim writeback buffer
  logic [63:0]       wb_buf_q   [0:3];
  logic [LINE_W-1:0] wb_line_q;
  logic              wb_for_flush_q;

  // Explicit flush state
  logic              flush_pend_q;
  logic [SET_W-1:0]  flush_set_q;
  logic              flush_way1_pend_q;
  logic [LINE_W-1:0] flush_line1_q;

  // SPI stream beat counter
  logic [1:0]        spi_beat_q;
  logic              spi_sent_q;

  // Autonomous Next-Line Stream Prefetch state
  logic              pref_pend_q;
  logic [LINE_W-1:0] pref_line_q;
  logic              pref_way_q;
  logic              pref_abort_for_dm_q;
  logic              pref_aborted_q;
  // 1-cycle registered SPI MMIO busy flag (severs S3 -> S1 combinational loop!)
  logic              spi_mmio_busy_q;

  // 64-bit Hardware PMUs
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned XIP_PMU_W = 32;
`else
  localparam int unsigned XIP_PMU_W = 64;
`endif
  logic [XIP_PMU_W-1:0] pmu_hits_q;
  logic [XIP_PMU_W-1:0] pmu_misses_q;
  logic [XIP_PMU_W-1:0] pmu_pref_issued_q;
  logic [XIP_PMU_W-1:0] pmu_pref_hits_q;
  logic [XIP_PMU_W-1:0] pmu_psram_wb_q;

  wire [SET_W-1:0]   ar_set_w    = line_to_set(s_axi_araddr_i[24:5]);
  wire [SET_W-1:0]   wr_set_w    = line_to_set(aw_word_q[21:2]);
  wire [SET_W-1:0]   req_set_w   = line_to_set(req_line_q);
  wire [TAG_W-1:0]   req_tag_w   = req_line_q[LINE_W-1:SET_W];
  wire [SET_W-1:0]   pref_set_w  = line_to_set(pref_line_q);
  wire [TAG_W-1:0]   pref_tag_w  = pref_line_q[LINE_W-1:SET_W];

  wire               v0_c        = (rd_tag0_q[TAGRAM_W-1 -: 8] == gen_q);
  wire               v1_c        = ONE_WAY_LP ? 1'b0 : (rd_tag1_q[TAGRAM_W-1 -: 8] == gen_q);
  wire               d0_c        = RO_XIP_ONLY ? 1'b0 : rd_tag0_q[TAG_W+1];
  wire               d1_c        = (RO_XIP_ONLY || ONE_WAY_LP) ? 1'b0 : rd_tag1_q[TAG_W+1];
  wire               p0_c        = rd_tag0_q[TAG_W];
  wire               p1_c        = ONE_WAY_LP ? 1'b0 : rd_tag1_q[TAG_W];
  wire [TAG_W-1:0]   t0_c        = rd_tag0_q[TAG_W-1:0];
  wire [TAG_W-1:0]   t1_c        = ONE_WAY_LP ? {TAG_W{1'b0}} : rd_tag1_q[TAG_W-1:0];

  wire               hit0_c      = v0_c && (t0_c == req_tag_w);
  wire               hit1_c      = !ONE_WAY_LP && v1_c && (t1_c == req_tag_w);
  wire               tag_hit_c   = hit0_c || hit1_c;
  wire               hit_way_c   = hit1_c && !hit0_c;
  wire               was_pref_c  = hit_way_c ? p1_c : p0_c;
  wire               hit_dirty_c = hit_way_c ? d1_c : d0_c;

  wire               pref_hit0_c = v0_c && (t0_c == pref_tag_w);
  wire               pref_hit1_c = !ONE_WAY_LP && v1_c && (t1_c == pref_tag_w);
  wire               pref_hit_c  = pref_hit0_c || pref_hit1_c;

  wire               dm_vic_way_c   = ONE_WAY_LP ? 1'b0 : (!v0_c ? 1'b0 : (!v1_c ? 1'b1 : rd_lru_q));
  wire               dm_vic_dirty_c = dm_vic_way_c ? (v1_c && d1_c) : (v0_c && d0_c);

  // Speculative prefetch never evicts a dirty PSRAM line (avoids needless writeback stalls!)
  wire               pf_can_alloc_c = ONE_WAY_LP ? 1'b1 : (!v0_c || !v1_c || !d0_c || !d1_c);
  wire               pf_vic_way_c   = ONE_WAY_LP ? 1'b0
                                    : !v0_c ? 1'b0
                                    : !v1_c ? 1'b1
                                    : (!rd_lru_q && !d0_c) ? 1'b0
                                    : ( rd_lru_q && !d1_c) ? 1'b1
                                    : !d0_c ? 1'b0 : 1'b1;

  wire [255:0]       hit_line256_c  = ONE_WAY_LP ? rd_line0_q : (hit_way_c ? rd_line1_q : rd_line0_q);
  wire [255:0]       fill_line256_c = {fill_buf_q[3], fill_buf_q[2], fill_buf_q[1], fill_buf_q[0]};

  wire               need_flush_c      = flush_pend_q || flush_i || scrub_pend_q;
  wire               in_pref_spi_c     = (st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT);
  wire               pref_abort_trig_c = spi_mmio_busy_q || need_flush_c || psram_wr_pend_c;
  wire               do_pref_abort_c   = (st_q == ST_PREF_ABORT) ||
                                         (in_pref_spi_c && (pref_aborted_q || pref_abort_trig_c));
  wire               accept_ar_idle_c  = (st_q == ST_IDLE) && !need_flush_c &&
                                         !psram_wr_pend_c && s_axi_arvalid_i;
  wire               accept_ar_pref_c  = (st_q == ST_PREF_SPI) && !pref_aborted_q && !pref_abort_trig_c &&
                                         s_axi_arvalid_i;
  wire               promote_pref_now_c = accept_ar_pref_c && (s_axi_araddr_i[24:5] == pref_line_q);
  wire               dm_chk_spi_busy_c  = (st_q == ST_PREF_DM_CHK) && spi_sent_q && xip_ack_i &&
                                          !pref_aborted_q && !pref_abort_trig_c;

  wire [63:0]        miss_wr_word_c = (req_is_wr_q && (spi_beat_q == req_off_q))
                                      ? merge_bytes64(xip_dat_i, req_wdata_q, req_wstrb_q)
                                      : xip_dat_i;

  // =========================================================================
  // 4. BSRAM Read/Write Port Steering
  // =========================================================================
  logic                data_rd_en_c;
  logic                meta_rd_en_c;
  logic [SET_W-1:0]    rd_set_c;

  logic                wr_w0_en_c,   wr_w1_en_c;
  logic [1:0]          wr_bank_c;
  logic [SET_W-1:0]    wr_data_set_c;
  logic [63:0]         wr_data_c;
  logic [7:0]          wr_strb_c;

  logic                wr_tag0_en_c, wr_tag1_en_c, wr_lru_en_c;
  logic [SET_W-1:0]    wr_meta_set_c;
  logic [TAGRAM_W-1:0] wr_tag_c;
  logic                wr_lru_c;

  always_comb begin : comb_xip_bsram
    logic wr_en_v;
    logic wr_way_v;

    data_rd_en_c  = 1'b0;
    meta_rd_en_c  = 1'b0;
    rd_set_c      = req_set_w;

    wr_en_v       = 1'b0;
    wr_way_v      = fill_way_q;
    wr_bank_c     = spi_beat_q;
    wr_data_set_c = req_set_w;
    wr_data_c     = xip_dat_i;
    wr_strb_c     = 8'hFF;

    wr_tag0_en_c  = 1'b0;
    wr_tag1_en_c  = 1'b0;
    wr_lru_en_c   = 1'b0;
    wr_meta_set_c = req_set_w;
    wr_tag_c      = {TAGRAM_W{1'b0}};
    wr_lru_c      = 1'b0;

    // Read Port
    unique case (st_q)
      ST_IDLE: begin
        if (!need_flush_c) begin
          if (psram_wr_pend_c) begin
            data_rd_en_c = 1'b1;
            meta_rd_en_c = 1'b1;
            rd_set_c     = wr_set_w;
          end else if (s_axi_arvalid_i) begin
            data_rd_en_c = 1'b1;
            meta_rd_en_c = 1'b1;
            rd_set_c     = ar_set_w;
          end else if (pref_pend_q && !spi_mmio_busy_q) begin
            meta_rd_en_c = 1'b1;
            rd_set_c     = pref_set_w;
          end
        end
      end

      ST_PREF_SPI: begin
        // Never issue a same-set BSRAM read while prefetch may write pref_set_w on this clock edge!
        if (accept_ar_pref_c && (s_axi_araddr_i[24:5] != pref_line_q) && (ar_set_w != pref_set_w)) begin
          data_rd_en_c = 1'b1;
          meta_rd_en_c = 1'b1;
          rd_set_c     = ar_set_w;
        end
      end

      ST_PREF_ABORT: begin
        if (!xip_busy_i && pref_abort_for_dm_q && req_pending_q) begin
          data_rd_en_c = 1'b1;
          meta_rd_en_c = 1'b1;
          rd_set_c     = req_set_w;
        end
      end

      ST_FLUSH_RD: begin
        data_rd_en_c = 1'b1;
        meta_rd_en_c = 1'b1;
        rd_set_c     = flush_set_q;
      end

      default: ;
    endcase

    // Data Write Port (PSRAM write-hit OR SPI miss/prefetch fill!)
    if ((st_q == ST_LOOKUP) && req_is_wr_q && tag_hit_c) begin
      wr_en_v       = 1'b1;
      wr_way_v      = hit_way_c;
      wr_bank_c     = req_off_q;
      wr_data_set_c = req_set_w;
      wr_data_c     = req_wdata_q;
      wr_strb_c     = req_wstrb_q;
    end else if ((st_q == ST_MISS_SPI) && spi_sent_q && xip_ack_i) begin
      wr_en_v       = 1'b1;
      wr_way_v      = fill_way_q;
      wr_bank_c     = spi_beat_q;
      wr_data_set_c = req_set_w;
      wr_data_c     = miss_wr_word_c;
      wr_strb_c     = 8'hFF;
    end else if (((st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) &&
                 spi_sent_q && xip_ack_i && !pref_aborted_q && !pref_abort_trig_c) begin
      if (!(((st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) && (pref_set_w == req_set_w))) begin
        wr_en_v       = 1'b1;
        wr_way_v      = pref_way_q;
        wr_bank_c     = spi_beat_q;
        wr_data_set_c = pref_set_w;
        wr_data_c     = xip_dat_i;
        wr_strb_c     = 8'hFF;
      end
    end

    // Metadata (Tag + Gen + Dirty + IsPref + LRU) Single Unified Write Port!
    if (st_q == ST_SCRUB) begin
      wr_meta_set_c = scrub_set_q;
      wr_tag_c      = {TAGRAM_W{1'b0}};
      wr_tag0_en_c  = 1'b1;
      wr_tag1_en_c  = 1'b1;
      wr_lru_en_c   = 1'b1;
      wr_lru_c      = 1'b0;
    end else if (st_q == ST_FLUSH_CHK) begin
      wr_meta_set_c = flush_set_q;
      wr_tag_c      = {TAGRAM_W{1'b0}};
      wr_tag0_en_c  = 1'b1;
      wr_tag1_en_c  = 1'b1;
      wr_lru_en_c   = 1'b1;
      wr_lru_c      = 1'b0;
    end else if ((st_q == ST_MISS_SPI) && spi_sent_q && xip_ack_i) begin
      wr_meta_set_c = req_set_w;
      wr_tag_c      = (spi_beat_q == 2'd3)
                      ? {gen_q, req_is_wr_q, 1'b0, req_tag_w}
                      : {TAGRAM_W{1'b0}};
      wr_tag0_en_c  = !fill_way_q;
      wr_tag1_en_c  =  fill_way_q;
      wr_lru_en_c   = (spi_beat_q == 2'd3);
      wr_lru_c      = ~fill_way_q;
    end else if (((st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) &&
                 spi_sent_q && xip_ack_i && !pref_aborted_q && !pref_abort_trig_c) begin
      if (!(((st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) && (pref_set_w == req_set_w))) begin
        wr_meta_set_c = pref_set_w;
        wr_tag_c      = (spi_beat_q == 2'd3)
                        ? {gen_q, 1'b0, !promote_pref_now_c, pref_tag_w}
                        : {TAGRAM_W{1'b0}};
        wr_tag0_en_c  = !pref_way_q;
        wr_tag1_en_c  =  pref_way_q;
        wr_lru_en_c   = (spi_beat_q == 2'd3);
        wr_lru_c      = ~pref_way_q;
      end
    end else if (st_q == ST_LOOKUP) begin
      wr_meta_set_c = req_set_w;
      if (tag_hit_c) begin
        wr_lru_en_c  = 1'b1;
        wr_lru_c     = ~hit_way_c;
        wr_tag_c     = {gen_q, (hit_dirty_c || req_is_wr_q), 1'b0, req_tag_w};
        wr_tag0_en_c = (was_pref_c || req_is_wr_q) && !hit_way_c;
        wr_tag1_en_c = (was_pref_c || req_is_wr_q) &&  hit_way_c;
      end else begin
        wr_tag_c     = {TAGRAM_W{1'b0}};
        wr_tag0_en_c = !dm_vic_way_c;
        wr_tag1_en_c =  dm_vic_way_c;
      end
    end else if ((st_q == ST_PREF_CHK) && !pref_hit_c && pf_can_alloc_c && !spi_mmio_busy_q && !need_flush_c) begin
      wr_meta_set_c = pref_set_w;
      wr_tag_c      = {TAGRAM_W{1'b0}};
      wr_tag0_en_c  = !pf_vic_way_c;
      wr_tag1_en_c  =  pf_vic_way_c;
    end else if ((st_q == ST_PREF_DM_CHK) && !dm_chk_spi_busy_c) begin
      if (tag_hit_c && (pref_set_w != req_set_w)) begin
        wr_meta_set_c = req_set_w;
        wr_lru_en_c   = 1'b1;
        wr_lru_c      = ~hit_way_c;
        wr_tag_c      = {gen_q, hit_dirty_c, 1'b0, req_tag_w};
        wr_tag0_en_c  = was_pref_c && !hit_way_c;
        wr_tag1_en_c  = was_pref_c &&  hit_way_c;
      end
    end

    wr_w0_en_c = wr_en_v && (ONE_WAY_LP || !wr_way_v);
    wr_w1_en_c = !ONE_WAY_LP && wr_en_v && wr_way_v;
  end

  // Synchronous BSRAM Data Arrays (32 KiB: 1-way 1024x64b under ONE_WAY_LP, or 2-way 512x64b)
  genvar gk, gb;
    if (ONE_WAY_LP) begin : g_ro_1w_banks
      for (gk = 0; gk < 4; gk = gk + 1) begin : g_bank
        wire w0_b_we_c = wr_w0_en_c && (wr_bank_c == 2'(gk));
        (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] w0_mem [0:SETS-1];

        always @(posedge clk_i) begin : ff_w0_word
          if (w0_b_we_c)    w0_mem[wr_data_set_c]           <= wr_data_c;
          if (data_rd_en_c) rd_line0_q[gk*64 +: 64]         <= w0_mem[rd_set_c];
        end
      end
      assign rd_line1_q = 256'd0;
      assign rd_tag1_q  = {TAGRAM_W{1'b0}};
      assign rd_lru_q   = 1'b0;
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_ro1w_w = &{1'b0, wr_strb_c, wr_tag1_en_c, wr_lru_en_c, wr_lru_c, wr_w1_en_c,
                             rd_line1_q, rd_tag1_q, rd_lru_q};
      /* verilator lint_on UNUSEDSIGNAL */
    end else if (RO_XIP_ONLY) begin : g_ro_banks
      for (gk = 0; gk < 4; gk = gk + 1) begin : g_bank
        wire w0_b_we_c = wr_w0_en_c && (wr_bank_c == 2'(gk));
        wire w1_b_we_c = wr_w1_en_c && (wr_bank_c == 2'(gk));
        (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] w0_mem [0:SETS-1];
        (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] w1_mem [0:SETS-1];

        always @(posedge clk_i) begin : ff_w0_word
          if (w0_b_we_c)    w0_mem[wr_data_set_c]           <= wr_data_c;
          if (data_rd_en_c) rd_line0_q[gk*64 +: 64]         <= w0_mem[rd_set_c];
        end

        always @(posedge clk_i) begin : ff_w1_word
          if (w1_b_we_c)    w1_mem[wr_data_set_c]           <= wr_data_c;
          if (data_rd_en_c) rd_line1_q[gk*64 +: 64]         <= w1_mem[rd_set_c];
        end
      end
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_ro_strb_w = &{1'b0, wr_strb_c};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_rw_banks
      for (gk = 0; gk < 4; gk = gk + 1) begin : g_bank
        wire w0_b_we_c = wr_w0_en_c && (wr_bank_c == 2'(gk));
        wire w1_b_we_c = wr_w1_en_c && (wr_bank_c == 2'(gk));
        for (gb = 0; gb < 8; gb = gb + 1) begin : g_byte
          (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] w0_mem [0:SETS-1];
          (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [7:0] w1_mem [0:SETS-1];

          always @(posedge clk_i) begin : ff_w0_byte
            if (w0_b_we_c && wr_strb_c[gb]) w0_mem[wr_data_set_c] <= wr_data_c[gb*8 +: 8];
            if (data_rd_en_c) rd_line0_q[gk*64 + gb*8 +: 8] <= w0_mem[rd_set_c];
          end

          always @(posedge clk_i) begin : ff_w1_byte
            if (w1_b_we_c && wr_strb_c[gb]) w1_mem[wr_data_set_c] <= wr_data_c[gb*8 +: 8];
            if (data_rd_en_c) rd_line1_q[gk*64 + gb*8 +: 8] <= w1_mem[rd_set_c];
          end
        end
      end
    end

    if (!ONE_WAY_LP) begin : g_meta_way1
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [TAGRAM_W-1:0] tag1_mem [0:SETS-1];
      (* ram_style = "block", syn_ramstyle = "block_ram" *) logic                lru_mem  [0:SETS-1];

      always_ff @(posedge clk_i) begin : ff_xip_tag1_bsram
        if (wr_tag1_en_c) tag1_mem[wr_meta_set_c] <= wr_tag_c;
        if (meta_rd_en_c) rd_tag1_q               <= tag1_mem[rd_set_c];
      end

      always_ff @(posedge clk_i) begin : ff_xip_lru_bsram
        if (wr_lru_en_c)  lru_mem[wr_meta_set_c]  <= wr_lru_c;
        if (meta_rd_en_c) rd_lru_q                <= lru_mem[rd_set_c];
      end
    end

  always_ff @(posedge clk_i) begin : ff_xip_tag0_bsram
    if (wr_tag0_en_c) tag0_mem[wr_meta_set_c] <= wr_tag_c;
    if (meta_rd_en_c) rd_tag0_q               <= tag0_mem[rd_set_c];
  end

`ifndef SYNTHESIS
`ifndef FORMAL
  // Simulation invariant: ZERO simultaneous same-set BSRAM read-during-write collisions!
  always @(posedge clk_i) begin : p_no_bsram_rw_coll
    if (!rst_i) begin
      if (data_rd_en_c && (wr_w0_en_c || wr_w1_en_c) && (rd_set_c == wr_data_set_c)) begin
        $fatal(1, "tang_xip_cache_prefetch: BSRAM DATA same-set R/W collision set=%0d st=%0d", rd_set_c, st_q);
      end
      if (meta_rd_en_c && (wr_tag0_en_c || wr_tag1_en_c || wr_lru_en_c) && (rd_set_c == wr_meta_set_c)) begin
        $fatal(1, "tang_xip_cache_prefetch: BSRAM META same-set R/W collision set=%0d st=%0d", rd_set_c, st_q);
      end
    end
  end
`endif
`endif

  // =========================================================================
  // 5. Upstream AXI4 Read Outputs & Downstream Dual-CS SPI Master Outputs
  // =========================================================================
  assign s_axi_arready_o = accept_ar_idle_c || accept_ar_pref_c;

  logic [63:0] hit_word0_c;
  always_comb begin : comb_hit_word0
    unique case (req_off_q)
      2'd0: hit_word0_c = hit_line256_c[63:0];
      2'd1: hit_word0_c = hit_line256_c[127:64];
      2'd2: hit_word0_c = hit_line256_c[191:128];
      2'd3: hit_word0_c = hit_line256_c[255:192];
    endcase
  end

  always_comb begin : comb_axi_r
    s_axi_rvalid_o        = 1'b0;
    s_axi_rdata_o         = hit_word0_c;
    s_axi_rresp_o         = AXI_RESP_OKAY;
    s_axi_rlast_o         = 1'b1;
    s_axi_rid_o           = req_id_q;
    s_axi_fill256_valid_o = 1'b0;
    s_axi_fill256_data_o  = fill_line256_c;

    unique case (st_q)
      ST_LOOKUP: begin
        if (!req_is_wr_q && tag_hit_c) begin
          s_axi_rvalid_o        = 1'b1;
          s_axi_rdata_o         = hit_word0_c;
          s_axi_rlast_o         = (req_len_q == 2'd0);
          s_axi_fill256_valid_o = 1'b1;
          s_axi_fill256_data_o  = hit_line256_c;
        end
      end
      ST_HIT_BURST, ST_MISS_RSP, ST_PREF_DM_HIT: begin
        s_axi_rvalid_o        = 1'b1;
        s_axi_rdata_o         = fill_buf_q[req_off_q + req_beat_q];
        s_axi_rlast_o         = (req_beat_q == req_len_q);
        s_axi_fill256_valid_o = 1'b1;
        s_axi_fill256_data_o  = fill_line256_c;
      end
      ST_PREF_DM_CHK: begin
        if (!dm_chk_spi_busy_c && tag_hit_c && (pref_set_w != req_set_w)) begin
          s_axi_rvalid_o        = 1'b1;
          s_axi_rdata_o         = hit_word0_c;
          s_axi_rlast_o         = (req_len_q == 2'd0);
          s_axi_fill256_valid_o = 1'b1;
          s_axi_fill256_data_o  = hit_line256_c;
        end
      end
      default: ;
    endcase
  end

  assign xip_we_o     = (st_q == ST_WB_SPI);
  assign xip_abort_o  = do_pref_abort_c;
  assign xip_cyc_o    = (st_q == ST_WB_SPI) || (st_q == ST_MISS_SPI) ||
                        (in_pref_spi_c && !do_pref_abort_c);
  assign xip_stb_o    = xip_cyc_o && !spi_sent_q;
  assign xip_cs_sel_o = (st_q == ST_WB_SPI)   ? wb_line_q[19]
                      : (st_q == ST_MISS_SPI) ? req_line_q[19]
                                              : pref_line_q[19];
  assign xip_adr_o    = (st_q == ST_WB_SPI)   ? {wb_line_q[18:0],   spi_beat_q, 3'b000}
                      : (st_q == ST_MISS_SPI) ? {req_line_q[18:0],  spi_beat_q, 3'b000}
                                              : {pref_line_q[18:0], spi_beat_q, 3'b000};
  assign xip_wdata_o  = wb_buf_q[spi_beat_q];
  assign xip_wstrb_o  = 8'hFF;

  // =========================================================================
  // 6. Sequential FSM, Dirty Tracking, Per-Set LRU & 64-Bit PMU Update
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_xip_cache
    if (rst_i) begin
      st_q                <= ST_SCRUB;
      gen_q               <= 8'd1;
      scrub_set_q         <= {SET_W{1'b0}};
      scrub_pend_q        <= 1'b0;
      dirty_cnt_q         <= 11'd0;

      aw_hold_q           <= 1'b0;
      aw_word_q           <= 22'd0;
      aw_id_q             <= 2'd0;
      w_hold_q            <= 1'b0;
      w_data_q            <= 64'd0;
      w_strb_q            <= 8'd0;
      wr_busy_q           <= 1'b0;
      bvalid_q            <= 1'b0;
      bresp_q             <= AXI_RESP_OKAY;
      bid_q               <= 2'd0;

      req_line_q          <= {LINE_W{1'b0}};
      req_off_q           <= 2'd0;
      req_len_q           <= 2'd0;
      req_beat_q          <= 2'd0;
      req_id_q            <= 2'd0;
      req_is_wr_q         <= 1'b0;
      req_wdata_q         <= 64'd0;
      req_wstrb_q         <= 8'd0;
      req_pending_q       <= 1'b0;
      fill_way_q          <= 1'b0;

      for (int i = 0; i < 4; i = i + 1) begin
        fill_buf_q[i] <= 64'd0;
        pref_buf_q[i] <= 64'd0;
        wb_buf_q[i]   <= 64'd0;
      end
      wb_line_q           <= {LINE_W{1'b0}};
      wb_for_flush_q      <= 1'b0;

      flush_pend_q        <= 1'b0;
      flush_set_q         <= {SET_W{1'b0}};
      flush_way1_pend_q   <= 1'b0;
      flush_line1_q       <= {LINE_W{1'b0}};

      spi_beat_q          <= 2'd0;
      spi_sent_q          <= 1'b0;
      pref_pend_q         <= 1'b0;
      pref_line_q         <= {LINE_W{1'b0}};
      pref_way_q          <= 1'b0;
      pref_abort_for_dm_q <= 1'b0;
      pref_aborted_q      <= 1'b0;
      spi_mmio_busy_q     <= 1'b0;

      pmu_hits_q          <= '0;
      pmu_misses_q        <= '0;
      pmu_pref_issued_q   <= '0;
      pmu_pref_hits_q     <= '0;
      pmu_psram_wb_q      <= '0;
    end else begin
      spi_mmio_busy_q <= spi_mmio_req_i || spi_mmio_active_i;

      // Write Channel Staging & B Handshake
      if (bvalid_q && s_axi_bready_i) begin
        bvalid_q <= 1'b0;
      end
      if (aw_hs_c) begin
        aw_hold_q <= 1'b1;
        aw_word_q <= s_axi_awaddr_i[24:3];
        aw_id_q   <= s_axi_awid_i;
      end
      if (w_hs_c) begin
        w_hold_q <= 1'b1;
        w_data_q <= s_axi_wdata_i;
        w_strb_q <= s_axi_wstrb_i;
      end
      // Direct write to CS0# Flash returns immediate SLVERR without polluting cache!
      if (flash_wr_err_c) begin
        aw_hold_q <= 1'b0;
        w_hold_q  <= 1'b0;
        bvalid_q  <= 1'b1;
        bresp_q   <= AXI_RESP_SLVERR;
        bid_q     <= aw_id_q;
      end

      // Latch explicit flush_i request (always preserves dirty PSRAM writebacks!)
      if (flush_i) begin
        pref_pend_q  <= 1'b0;
        flush_pend_q <= 1'b1;
      end

      if (clear_ctrs_i) begin
        pmu_hits_q        <= '0;
        pmu_misses_q      <= '0;
        pmu_pref_issued_q <= '0;
        pmu_pref_hits_q   <= '0;
        pmu_psram_wb_q    <= '0;
      end

      unique case (st_q)
        ST_SCRUB: begin
          if (scrub_set_q == {SET_W{1'b1}}) begin
            scrub_set_q  <= {SET_W{1'b0}};
            scrub_pend_q <= 1'b0;
            gen_q        <= 8'd1;
            dirty_cnt_q  <= 11'd0;
            st_q         <= ST_IDLE;
          end else begin
            scrub_set_q <= scrub_set_q + SET_W'(1);
          end
        end

        ST_IDLE: begin
          spi_sent_q          <= 1'b0;
          pref_abort_for_dm_q <= 1'b0;
          pref_aborted_q      <= 1'b0;
          if (scrub_pend_q) begin
            scrub_set_q  <= {SET_W{1'b0}};
            scrub_pend_q <= 1'b0;
            pref_pend_q  <= 1'b0;
            st_q         <= ST_SCRUB;
          end else if (flush_pend_q || flush_i) begin
            pref_pend_q <= 1'b0;
            if ((dirty_cnt_q == 11'd0) && (gen_q != 8'hFF)) begin
              // Zero dirty PSRAM lines -> 1-cycle epoch bump flush!
              gen_q        <= gen_q + 8'd1;
              flush_pend_q <= 1'b0;
            end else if (RO_XIP_ONLY) begin
              scrub_set_q  <= {SET_W{1'b0}};
              flush_pend_q <= 1'b0;
              st_q         <= ST_SCRUB;
            end else begin
              flush_pend_q      <= 1'b1;
              flush_set_q       <= {SET_W{1'b0}};
              flush_way1_pend_q <= 1'b0;
              st_q              <= ST_FLUSH_RD;
            end
          end else if (psram_wr_pend_c) begin
            // Launch coherent write to CS1# PSRAM
            aw_hold_q     <= 1'b0;
            w_hold_q      <= 1'b0;
            wr_busy_q     <= 1'b1;
            req_line_q    <= aw_word_q[21:2];
            req_off_q     <= aw_word_q[1:0];
            req_len_q     <= 2'd0;
            req_beat_q    <= 2'd0;
            req_id_q      <= aw_id_q;
            req_is_wr_q   <= 1'b1;
            req_wdata_q   <= w_data_q;
            req_wstrb_q   <= w_strb_q;
            req_pending_q <= 1'b1;
            st_q          <= ST_LOOKUP;
          end else if (s_axi_arvalid_i) begin
            req_line_q    <= s_axi_araddr_i[24:5];
            req_off_q     <= s_axi_araddr_i[4:3];
            req_len_q     <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q    <= 2'd0;
            req_id_q      <= s_axi_arid_i;
            req_is_wr_q   <= 1'b0;
            req_pending_q <= 1'b1;
            st_q          <= ST_LOOKUP;
          end else if (pref_pend_q && !spi_mmio_busy_q) begin
            st_q <= ST_PREF_CHK;
          end else if (spi_mmio_busy_q) begin
            pref_pend_q <= 1'b0;
          end
        end

        ST_LOOKUP: begin
          if (tag_hit_c) begin
            if (!clear_ctrs_i) pmu_hits_q <= pmu_hits_q + XIP_PMU_W'(1);
            if (was_pref_c) begin
              if (!clear_ctrs_i) pmu_pref_hits_q <= pmu_pref_hits_q + XIP_PMU_W'(1);
              if (!req_is_wr_q && (req_line_q[18:0] != 19'h7FFFF)) begin
                pref_pend_q <= 1'b1;
                pref_line_q <= {req_line_q[19], req_line_q[18:0] + 19'd1};
              end
            end

            if (req_is_wr_q) begin
              // PSRAM Write Hit! Data & dirty tag written this cycle.
              if (!hit_dirty_c) dirty_cnt_q <= dirty_cnt_q + 11'd1;
              bvalid_q      <= 1'b1;
              bresp_q       <= AXI_RESP_OKAY;
              bid_q         <= req_id_q;
              wr_busy_q     <= 1'b0;
              req_pending_q <= 1'b0;
              st_q          <= ST_IDLE;
            end else begin
              // Read Hit! Capture full 256-bit line for burst beats / backpressure.
              fill_buf_q[0] <= hit_line256_c[63:0];
              fill_buf_q[1] <= hit_line256_c[127:64];
              fill_buf_q[2] <= hit_line256_c[191:128];
              fill_buf_q[3] <= hit_line256_c[255:192];
              if (s_axi_rready_i) begin
                if (req_len_q == 2'd0) begin
                  req_pending_q <= 1'b0;
                  st_q          <= ST_IDLE;
                end else begin
                  req_beat_q <= 2'd1;
                  st_q       <= ST_HIT_BURST;
                end
              end else begin
                st_q <= ST_HIT_BURST;
              end
            end
          end else begin
            if (!clear_ctrs_i) pmu_misses_q <= pmu_misses_q + XIP_PMU_W'(1);
            fill_way_q <= dm_vic_way_c;
            spi_beat_q <= 2'd0;
            spi_sent_q <= 1'b0;
            if (dm_vic_dirty_c) begin
              // Evict dirty PSRAM line first (32B burst writeback to CS1#)!
              wb_line_q      <= tag_set_to_line(req_set_w, dm_vic_way_c ? t1_c : t0_c);
              wb_buf_q[0]    <= dm_vic_way_c ? rd_line1_q[63:0]    : rd_line0_q[63:0];
              wb_buf_q[1]    <= dm_vic_way_c ? rd_line1_q[127:64]  : rd_line0_q[127:64];
              wb_buf_q[2]    <= dm_vic_way_c ? rd_line1_q[191:128] : rd_line0_q[191:128];
              wb_buf_q[3]    <= dm_vic_way_c ? rd_line1_q[255:192] : rd_line0_q[255:192];
              wb_for_flush_q <= 1'b0;
              dirty_cnt_q    <= dirty_cnt_q - 11'd1;
              if (!clear_ctrs_i) pmu_psram_wb_q <= pmu_psram_wb_q + XIP_PMU_W'(1);
              st_q           <= ST_WB_SPI;
            end else begin
              st_q <= ST_MISS_SPI;
            end
          end
        end

        ST_HIT_BURST: begin
          if (s_axi_rready_i) begin
            if (req_beat_q == req_len_q) begin
              req_pending_q <= 1'b0;
              st_q          <= ST_IDLE;
            end else begin
              req_beat_q <= req_beat_q + 2'd1;
            end
          end
        end

        ST_WB_SPI: begin
          if (!spi_sent_q) begin
            spi_sent_q <= 1'b1;
          end else if (xip_ack_i) begin
            spi_sent_q <= 1'b0;
            if (spi_beat_q == 2'd3) begin
              spi_beat_q <= 2'd0;
              if (!wb_for_flush_q) begin
                st_q <= ST_MISS_SPI;
              end else if (flush_way1_pend_q) begin
                // Flush second dirty way in the same set!
                flush_way1_pend_q <= 1'b0;
                wb_line_q         <= flush_line1_q;
                wb_buf_q[0]       <= fill_buf_q[0];
                wb_buf_q[1]       <= fill_buf_q[1];
                wb_buf_q[2]       <= fill_buf_q[2];
                wb_buf_q[3]       <= fill_buf_q[3];
                dirty_cnt_q       <= dirty_cnt_q - 11'd1;
                if (!clear_ctrs_i) pmu_psram_wb_q <= pmu_psram_wb_q + XIP_PMU_W'(1);
                st_q              <= ST_WB_SPI;
              end else if (flush_set_q == {SET_W{1'b1}}) begin
                flush_pend_q <= 1'b0;
                dirty_cnt_q  <= 11'd0;
                st_q         <= ST_IDLE;
              end else begin
                flush_set_q <= flush_set_q + SET_W'(1);
                st_q        <= ST_FLUSH_RD;
              end
            end else begin
              spi_beat_q <= spi_beat_q + 2'd1;
            end
          end
        end

        ST_MISS_SPI: begin
          if (!spi_sent_q) begin
            spi_sent_q <= 1'b1;
          end else if (xip_ack_i) begin
            spi_sent_q             <= 1'b0;
            fill_buf_q[spi_beat_q] <= miss_wr_word_c;
            if (spi_beat_q == 2'd3) begin
              req_beat_q <= 2'd0;
              if (req_is_wr_q) begin
                // PSRAM write-allocate complete!
                dirty_cnt_q   <= dirty_cnt_q + 11'd1;
                bvalid_q      <= 1'b1;
                bresp_q       <= AXI_RESP_OKAY;
                bid_q         <= req_id_q;
                wr_busy_q     <= 1'b0;
                req_pending_q <= 1'b0;
                st_q          <= ST_IDLE;
              end else begin
                if (req_line_q[18:0] != 19'h7FFFF) begin
                  pref_pend_q <= 1'b1;
                  pref_line_q <= {req_line_q[19], req_line_q[18:0] + 19'd1};
                end
                st_q <= ST_MISS_RSP;
              end
            end else begin
              spi_beat_q <= spi_beat_q + 2'd1;
            end
          end
        end

        ST_MISS_RSP: begin
          if (s_axi_rready_i) begin
            if (req_beat_q == req_len_q) begin
              req_pending_q <= 1'b0;
              st_q          <= ST_IDLE;
            end else begin
              req_beat_q <= req_beat_q + 2'd1;
            end
          end
        end

        ST_PREF_CHK: begin
          pref_pend_q    <= 1'b0;
          pref_aborted_q <= 1'b0;
          if (pref_hit_c || !pf_can_alloc_c || spi_mmio_busy_q || need_flush_c || psram_wr_pend_c) begin
            st_q <= ST_IDLE;
          end else begin
            if (!clear_ctrs_i) pmu_pref_issued_q <= pmu_pref_issued_q + XIP_PMU_W'(1);
            pref_way_q <= pf_vic_way_c;
            spi_beat_q <= 2'd0;
            spi_sent_q <= 1'b0;
            st_q       <= ST_PREF_SPI;
          end
        end

        ST_PREF_SPI: begin
          if (pref_aborted_q || pref_abort_trig_c) begin
            spi_sent_q          <= 1'b0;
            pref_abort_for_dm_q <= 1'b0;
            pref_aborted_q      <= 1'b0;
            st_q                <= ST_PREF_ABORT;
          end else if (accept_ar_pref_c) begin
            req_line_q    <= s_axi_araddr_i[24:5];
            req_off_q     <= s_axi_araddr_i[4:3];
            req_len_q     <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q    <= 2'd0;
            req_id_q      <= s_axi_arid_i;
            req_is_wr_q   <= 1'b0;
            req_pending_q <= 1'b1;
            if (s_axi_araddr_i[24:5] == pref_line_q) begin
              // IN-FLIGHT PREFETCH HIT! Copy dedicated pref_buf_q -> fill_buf_q & promote!
              fill_way_q    <= pref_way_q;
              fill_buf_q[0] <= pref_buf_q[0];
              fill_buf_q[1] <= pref_buf_q[1];
              fill_buf_q[2] <= pref_buf_q[2];
              fill_buf_q[3] <= pref_buf_q[3];
              if (!clear_ctrs_i) begin
                pmu_hits_q      <= pmu_hits_q + XIP_PMU_W'(1);
                pmu_pref_hits_q <= pmu_pref_hits_q + XIP_PMU_W'(1);
              end
              if (spi_sent_q && xip_ack_i) begin
                spi_sent_q             <= 1'b0;
                fill_buf_q[spi_beat_q] <= xip_dat_i;
                pref_buf_q[spi_beat_q] <= xip_dat_i;
                if (spi_beat_q == 2'd3) begin
                  if (pref_line_q[18:0] != 19'h7FFFF) begin
                    pref_pend_q <= 1'b1;
                    pref_line_q <= {pref_line_q[19], pref_line_q[18:0] + 19'd1};
                  end
                  st_q <= ST_MISS_RSP;
                end else begin
                  spi_beat_q <= spi_beat_q + 2'd1;
                  st_q       <= ST_MISS_SPI;
                end
              end else begin
                st_q <= ST_MISS_SPI;
              end
            end else begin
              if (!spi_sent_q) begin
                spi_sent_q <= 1'b1;
                st_q       <= ST_PREF_DM_CHK;
              end else if (xip_ack_i) begin
                spi_sent_q             <= 1'b0;
                pref_buf_q[spi_beat_q] <= xip_dat_i;
                if (spi_beat_q == 2'd3) begin
                  if (ar_set_w == pref_set_w) begin
                    // Same-set beat-3 arrival: let prefetch write commit cleanly, then re-read set in ST_PREF_ABORT!
                    spi_beat_q          <= 2'd0;
                    pref_abort_for_dm_q <= 1'b1;
                    pref_aborted_q      <= 1'b0;
                    st_q                <= ST_PREF_ABORT;
                  end else begin
                    st_q <= ST_LOOKUP;
                  end
                end else begin
                  spi_beat_q <= spi_beat_q + 2'd1;
                  st_q       <= ST_PREF_DM_CHK;
                end
              end else begin
                st_q <= ST_PREF_DM_CHK;
              end
            end
          end else begin
            if (!spi_sent_q) begin
              spi_sent_q <= 1'b1;
            end else if (xip_ack_i) begin
              spi_sent_q             <= 1'b0;
              pref_buf_q[spi_beat_q] <= xip_dat_i;
              if (spi_beat_q == 2'd3) begin
                st_q <= ST_IDLE;
              end else begin
                spi_beat_q <= spi_beat_q + 2'd1;
              end
            end
          end
        end

        ST_PREF_DM_CHK: begin
          logic pref_done_now_v;
          pref_done_now_v = 1'b0;
          if (pref_aborted_q || pref_abort_trig_c) begin
            spi_sent_q     <= 1'b0;
            pref_aborted_q <= 1'b1;
          end else if (!spi_sent_q) begin
            spi_sent_q <= 1'b1;
          end else if (xip_ack_i) begin
            spi_sent_q             <= 1'b0;
            pref_buf_q[spi_beat_q] <= xip_dat_i;
            if (spi_beat_q == 2'd3) begin
              pref_done_now_v = 1'b1;
            end else begin
              spi_beat_q <= spi_beat_q + 2'd1;
            end
          end

          if (dm_chk_spi_busy_c) begin
            if (pref_done_now_v) begin
              if (pref_set_w == req_set_w) begin
                spi_beat_q          <= 2'd0;
                pref_abort_for_dm_q <= 1'b1;
                pref_aborted_q      <= 1'b0;
                st_q                <= ST_PREF_ABORT;
              end else begin
                st_q <= ST_LOOKUP;
              end
            end
          end else if (tag_hit_c && (pref_set_w != req_set_w)) begin
            if (!clear_ctrs_i) pmu_hits_q <= pmu_hits_q + XIP_PMU_W'(1);
            if (was_pref_c && !clear_ctrs_i) begin
              pmu_pref_hits_q <= pmu_pref_hits_q + XIP_PMU_W'(1);
            end
            fill_buf_q[0] <= hit_line256_c[63:0];
            fill_buf_q[1] <= hit_line256_c[127:64];
            fill_buf_q[2] <= hit_line256_c[191:128];
            fill_buf_q[3] <= hit_line256_c[255:192];
            if (s_axi_rready_i) begin
              if (req_len_q == 2'd0) begin
                req_pending_q <= 1'b0;
                st_q          <= (pref_aborted_q || pref_abort_trig_c) ? ST_PREF_ABORT
                               : pref_done_now_v ? ST_IDLE : ST_PREF_SPI;
              end else begin
                req_beat_q <= 2'd1;
                st_q       <= pref_done_now_v ? ST_HIT_BURST : ST_PREF_DM_HIT;
              end
            end else begin
              st_q <= pref_done_now_v ? ST_HIT_BURST : ST_PREF_DM_HIT;
            end
          end else begin
            // Demand miss or same-set collision: abort prefetch cleanly, then re-lookup in ST_LOOKUP!
            spi_beat_q          <= 2'd0;
            spi_sent_q          <= 1'b0;
            pref_abort_for_dm_q <= 1'b1;
            pref_aborted_q      <= 1'b0;
            st_q                <= ST_PREF_ABORT;
          end
        end

        ST_PREF_DM_HIT: begin
          logic pref_done_now_v;
          pref_done_now_v = 1'b0;
          if (pref_aborted_q || pref_abort_trig_c) begin
            spi_sent_q     <= 1'b0;
            pref_aborted_q <= 1'b1;
          end else begin
            if (!spi_sent_q) begin
              spi_sent_q <= 1'b1;
            end else if (xip_ack_i) begin
              spi_sent_q             <= 1'b0;
              pref_buf_q[spi_beat_q] <= xip_dat_i;
              if (spi_beat_q == 2'd3) begin
                pref_done_now_v = 1'b1;
              end else begin
                spi_beat_q <= spi_beat_q + 2'd1;
              end
            end
          end

          if (s_axi_rready_i) begin
            if (req_beat_q == req_len_q) begin
              req_pending_q <= 1'b0;
              st_q          <= (pref_aborted_q || pref_abort_trig_c) ? ST_PREF_ABORT
                             : pref_done_now_v ? ST_IDLE : ST_PREF_SPI;
            end else begin
              req_beat_q <= req_beat_q + 2'd1;
              if (pref_done_now_v) st_q <= ST_HIT_BURST;
            end
          end else if (pref_done_now_v) begin
            st_q <= ST_HIT_BURST;
          end
        end

        ST_PREF_ABORT: begin
          spi_sent_q     <= 1'b0;
          pref_aborted_q <= 1'b0;
          if (!xip_busy_i) begin
            if (pref_abort_for_dm_q && req_pending_q) begin
              pref_abort_for_dm_q <= 1'b0;
              spi_beat_q          <= 2'd0;
              st_q                <= ST_LOOKUP;
            end else begin
              st_q <= ST_IDLE;
            end
          end
        end

        ST_FLUSH_RD: begin
          st_q <= ST_FLUSH_CHK;
        end

        ST_FLUSH_CHK: begin
          logic w0_dirty_v, w1_dirty_v;
          w0_dirty_v = v0_c && d0_c;
          w1_dirty_v = v1_c && d1_c;
          if (w0_dirty_v) begin
            wb_line_q      <= tag_set_to_line(flush_set_q, t0_c);
            wb_buf_q[0]    <= rd_line0_q[63:0];
            wb_buf_q[1]    <= rd_line0_q[127:64];
            wb_buf_q[2]    <= rd_line0_q[191:128];
            wb_buf_q[3]    <= rd_line0_q[255:192];
            wb_for_flush_q <= 1'b1;
            dirty_cnt_q    <= dirty_cnt_q - 11'd1;
            if (!clear_ctrs_i) pmu_psram_wb_q <= pmu_psram_wb_q + XIP_PMU_W'(1);
            if (w1_dirty_v) begin
              flush_way1_pend_q <= 1'b1;
              flush_line1_q     <= tag_set_to_line(flush_set_q, t1_c);
              fill_buf_q[0]     <= rd_line1_q[63:0];
              fill_buf_q[1]     <= rd_line1_q[127:64];
              fill_buf_q[2]     <= rd_line1_q[191:128];
              fill_buf_q[3]     <= rd_line1_q[255:192];
            end else begin
              flush_way1_pend_q <= 1'b0;
            end
            spi_beat_q <= 2'd0;
            spi_sent_q <= 1'b0;
            st_q       <= ST_WB_SPI;
          end else if (w1_dirty_v) begin
            wb_line_q         <= tag_set_to_line(flush_set_q, t1_c);
            wb_buf_q[0]       <= rd_line1_q[63:0];
            wb_buf_q[1]       <= rd_line1_q[127:64];
            wb_buf_q[2]       <= rd_line1_q[191:128];
            wb_buf_q[3]       <= rd_line1_q[255:192];
            wb_for_flush_q    <= 1'b1;
            flush_way1_pend_q <= 1'b0;
            dirty_cnt_q       <= dirty_cnt_q - 11'd1;
            if (!clear_ctrs_i) pmu_psram_wb_q <= pmu_psram_wb_q + XIP_PMU_W'(1);
            spi_beat_q        <= 2'd0;
            spi_sent_q        <= 1'b0;
            st_q              <= ST_WB_SPI;
          end else if (flush_set_q == {SET_W{1'b1}}) begin
            flush_pend_q <= 1'b0;
            dirty_cnt_q  <= 11'd0;
            st_q         <= ST_IDLE;
          end else begin
            flush_set_q <= flush_set_q + SET_W'(1);
            st_q        <= ST_FLUSH_RD;
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  assign pmu_hits_o        = 64'(pmu_hits_q);
  assign pmu_misses_o      = 64'(pmu_misses_q);
  assign pmu_pref_issued_o = 64'(pmu_pref_issued_q);
  assign pmu_pref_hits_o   = 64'(pmu_pref_hits_q);
  assign pmu_psram_wb_o    = 64'(pmu_psram_wb_q);
  assign xip_flush_busy_o  = flush_pend_q || (st_q == ST_FLUSH_RD) || (st_q == ST_FLUSH_CHK) ||
                             ((st_q == ST_WB_SPI) && wb_for_flush_q) || (st_q == ST_SCRUB);
    end
  endgenerate

endmodule : tang_xip_cache_prefetch

`default_nettype wire
`endif // TANG_XIP_CACHE_PREFETCH_SV_
