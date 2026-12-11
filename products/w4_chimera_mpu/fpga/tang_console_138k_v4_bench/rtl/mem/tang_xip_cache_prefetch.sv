// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_xip_cache_prefetch.sv -- 32 KiB 2-Way Set-Associative Hardware XIP Cache
// + Autonomous Next-Line Stream Prefetcher (`512 sets x 2 ways x 32 B`)
// fronting `tang_spi_flash` (`0x2000_0000 .. 0x207F_FFFF`, 8 MiB W25Q64).
//
// Features:
//   * 2-Way Set-Associative with Bijective XOR Set Hash (`line[8:0] ^ line[17:9]`)
//     and True Per-Set LRU Replacement: eliminates `.text` vs `.rodata` vs
//     RTOS-ISR conflict thrashing across 32 KiB / 64 KiB boundaries!
//   * Serves BOTH L1 I-Cache 4-beat AXI4 INCR refills (`ARLEN=3`, 4 cycles on hit!)
//     AND D-Side `.rodata` / `const` / string / jump-table single-beat loads
//     (`ARLEN=0`, 1-cycle hit!).
//   * Autonomous Next-Line Stream Prefetcher:
//       - On any 32B demand miss to line `L` (or demand hit on a prefetched line `L`),
//         checks `L+1` and if absent keeps SPI `CS#` continuously asserted to
//         stream `L+1` (+32B) with ZERO 32-bit `0x03 + addr24` header overhead.
//       - If a new demand hits in-flight prefetch `L+1`, promotes seamlessly with
//         zero SPI restart (`pmu_pref_hits++`).
//       - If a new demand hits an already-cached line while prefetching, serves
//         the demand immediately without aborting the background prefetch.
//       - Cleanly aborts background prefetch on new uncached demand miss or any
//         SPI MMIO (`0x1004_0000`) register access.
//   * 64-bit Hardware PMU Counters: `pmu_hits_o`, `pmu_misses_o`,
//     `pmu_pref_issued_o`, `pmu_pref_hits_o`.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod,
// Clean under Verilator `-Wall` and GowinSynthesis.
// ============================================================================

`ifndef TANG_XIP_CACHE_PREFETCH_SV_
`define TANG_XIP_CACHE_PREFETCH_SV_

`default_nettype none

module tang_xip_cache_prefetch #(
    parameter int unsigned LINES = 1024 // Total 32B lines across 2 ways (512 sets x 2 ways = 32 KiB)
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        clear_ctrs_i = 1'b0,
    input  logic        flush_i      = 1'b0,

    // Upstream AXI4 Read-Only Slave (`0x2000_0000..0x207F_FFFF`, 23-bit offset)
    input  logic        s_axi_arvalid_i,
    output logic        s_axi_arready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [22:0] s_axi_araddr_i,
    input  logic [7:0]  s_axi_arlen_i,   // 0 (1 beat) or 3 (4-beat 32B burst)
    input  logic [1:0]  s_axi_arid_i,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic        s_axi_rvalid_o,
    input  logic        s_axi_rready_i,
    output logic [63:0] s_axi_rdata_o,
    output logic [1:0]  s_axi_rresp_o,
    output logic        s_axi_rlast_o,
    output logic [1:0]  s_axi_rid_o,

    // AXI4 Write Slave (Read-Only window -> immediate SLVERR)
    input  logic        s_axi_awvalid_i,
    output logic        s_axi_awready_o,
    input  logic        s_axi_wvalid_i,
    output logic        s_axi_wready_o,
    output logic        s_axi_bvalid_o,
    input  logic        s_axi_bready_i,
    output logic [1:0]  s_axi_bresp_o,

    // SPI MMIO Coordination (yield & abort background prefetch cleanly!)
    input  logic        spi_mmio_req_i,
    input  logic        spi_mmio_active_i,

    // Downstream 64-bit XIP Stream Master (to `tang_spi_flash`)
    output logic        xip_cyc_o,
    output logic        xip_stb_o,
    output logic        xip_we_o,
    output logic [22:0] xip_adr_o,
    output logic        xip_abort_o,
    input  logic        xip_ack_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        xip_err_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] xip_dat_i,
    input  logic        xip_busy_i,

    // 64-bit Hardware PMU Counters
    output logic [63:0] pmu_hits_o,
    output logic [63:0] pmu_misses_o,
    output logic [63:0] pmu_pref_issued_o,
    output logic [63:0] pmu_pref_hits_o
);

  localparam int unsigned SETS          = LINES / 2;           // 512 sets
  localparam int unsigned SET_W         = $clog2(SETS);        // 9
  localparam int unsigned WORDS_PER_WAY = SETS * 4;            // 2048 x 64b words/way
  localparam int unsigned WIDX_W        = SET_W + 2;           // 11
  localparam int unsigned LINE_W        = 18;                  // 23 - 5 = 18-bit 32B line ID
  localparam int unsigned TAG_W         = LINE_W - SET_W;      // 9-bit tag

  // Bijective XOR set hash: given (set = lo ^ hi, tag = hi), lo = set ^ tag!
  function automatic logic [SET_W-1:0] line_to_set(input logic [LINE_W-1:0] ln);
    return ln[SET_W-1:0] ^ ln[LINE_W-1 : LINE_W-SET_W];
  endfunction

  // =========================================================================
  // 1. Unreset Synchronous 1R1W BSRAM Arrays (2 Ways x 16 KiB + 2x18b Tag + LRU)
  //    Tag Entry Format (18 bits -> exact 1 SDPX9B/DPX9B per way, 0 FF arrays!):
  //      [17:10] = 8-bit generation epoch (`valid` iff `entry[17:10] == gen_q`)
  //      [9]     = `is_pref` (1 = prefetched line not yet touched by demand)
  //      [8:0]   = 9-bit tag (`line[17:9]`)
  // =========================================================================
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w0_h0_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w0_h1_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w0_h2_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w0_h3_mem [0:WORDS_PER_WAY-1];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w1_h0_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w1_h1_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w1_h2_mem [0:WORDS_PER_WAY-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] w1_h3_mem [0:WORDS_PER_WAY-1];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [17:0] tag0_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [17:0] tag1_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic        lru_mem  [0:SETS-1];

  logic [15:0] rd0_h0_q, rd0_h1_q, rd0_h2_q, rd0_h3_q;
  logic [15:0] rd1_h0_q, rd1_h1_q, rd1_h2_q, rd1_h3_q;
  logic [17:0] rd_tag0_q, rd_tag1_q;
  logic        rd_lru_q;

  logic [7:0]       gen_q;
  logic [SET_W-1:0] scrub_set_q;
  logic             scrub_pend_q;

  wire [63:0] bsram_rdat0_w = {rd0_h3_q, rd0_h2_q, rd0_h1_q, rd0_h0_q};
  wire [63:0] bsram_rdat1_w = {rd1_h3_q, rd1_h2_q, rd1_h1_q, rd1_h0_q};

  // =========================================================================
  // 2. Write Channel Error Responder (XIP Window is Read-Only -> SLVERR)
  // =========================================================================
  logic wr_aw_seen_q, wr_w_seen_q, wr_bvalid_q;

  assign s_axi_awready_o = !wr_bvalid_q && !wr_aw_seen_q;
  assign s_axi_wready_o  = !wr_bvalid_q && !wr_w_seen_q;
  assign s_axi_bvalid_o  = wr_bvalid_q;
  assign s_axi_bresp_o   = 2'b10; // SLVERR

  // =========================================================================
  // 3. Main XIP Cache + Autonomous Next-Line Stream Prefetcher FSM
  // =========================================================================
  typedef enum logic [3:0] {
    ST_SCRUB        = 4'd0,
    ST_IDLE         = 4'd1,
    ST_LOOKUP       = 4'd2,
    ST_HIT_BURST    = 4'd3,
    ST_MISS_SPI     = 4'd4,
    ST_MISS_RSP     = 4'd5,
    ST_PREF_CHK     = 4'd6,
    ST_PREF_SPI     = 4'd7,
    ST_PREF_DM_CHK  = 4'd8,
    ST_PREF_DM_HIT  = 4'd9,
    ST_PREF_ABORT   = 4'd10
  } xip_cache_st_e;

  xip_cache_st_e st_q;

  // Latched demand AXI4 request
  logic [LINE_W-1:0] req_line_q;
  logic [1:0]        req_off_q;
  logic [1:0]        req_len_q;    // 0 (1 beat) or 3 (4 beats)
  logic [1:0]        req_beat_q;
  logic [1:0]        req_id_q;
  logic              req_pending_q;
  logic              req_way_q;    // Hit way latched for burst beats 1..3
  logic              fill_way_q;   // Victim way latched for demand miss fill

  // 4-beat line capture buffer (serves miss responses at 1 beat/cycle with zero stall!)
  logic [63:0]       fill_buf_q [0:3];
  logic [1:0]        spi_beat_q;
  logic              spi_sent_q;

  // Autonomous Next-Line Stream Prefetch state
  logic              pref_pend_q;
  logic [LINE_W-1:0] pref_line_q;
  logic              pref_way_q;   // Victim way latched for background prefetch
  logic              pref_abort_for_dm_q;
  // 1-cycle registered SPI MMIO request/active flag (severs u_axi_hub S3 -> S1 combinational loop!)
  logic              spi_mmio_busy_q;

  // 64-bit Hardware PMUs
  logic [63:0]       pmu_hits_q;
  logic [63:0]       pmu_misses_q;
  logic [63:0]       pmu_pref_issued_q;
  logic [63:0]       pmu_pref_hits_q;

  wire [SET_W-1:0]  ar_set_w    = line_to_set(s_axi_araddr_i[22:5]);
  wire [SET_W-1:0]  req_set_w   = line_to_set(req_line_q);
  wire [TAG_W-1:0]  req_tag_w   = req_line_q[LINE_W-1:SET_W];
  wire [SET_W-1:0]  pref_set_w  = line_to_set(pref_line_q);
  wire [TAG_W-1:0]  pref_tag_w  = pref_line_q[LINE_W-1:SET_W];

  wire              v0_c        = (rd_tag0_q[17:10] == gen_q);
  wire              v1_c        = (rd_tag1_q[17:10] == gen_q);
  wire              hit0_c      = v0_c && (rd_tag0_q[8:0] == req_tag_w);
  wire              hit1_c      = v1_c && (rd_tag1_q[8:0] == req_tag_w);
  wire              tag_hit_c   = hit0_c || hit1_c;
  wire              hit_way_c   = hit1_c && !hit0_c;
  wire              was_pref_c  = hit_way_c ? rd_tag1_q[9] : rd_tag0_q[9];

  wire              pref_hit0_c = v0_c && (rd_tag0_q[8:0] == pref_tag_w);
  wire              pref_hit1_c = v1_c && (rd_tag1_q[8:0] == pref_tag_w);
  wire              pref_hit_c  = pref_hit0_c || pref_hit1_c;

  wire              dm_vic_way_c = !v0_c ? 1'b0 : (!v1_c ? 1'b1 : rd_lru_q);
  wire              pf_vic_way_c = !v0_c ? 1'b0 : (!v1_c ? 1'b1 : rd_lru_q);

  // =========================================================================
  // 4. BSRAM Read/Write Port Steering
  // =========================================================================
  logic              data_rd_en_c;
  logic              meta_rd_en_c;
  logic [WIDX_W-1:0] rd_widx_c;
  logic [SET_W-1:0]  rd_set_c;

  logic              wr_w0_en_c,   wr_w1_en_c;
  logic              wr_tag0_en_c, wr_tag1_en_c, wr_lru_en_c;
  logic [WIDX_W-1:0] wr_widx_c;
  logic [SET_W-1:0]  wr_set_c;
  logic [17:0]       wr_tag_c;
  logic              wr_lru_c;

  wire accept_ar_idle_c   = (st_q == ST_IDLE) && !flush_i && !scrub_pend_q && s_axi_arvalid_i;
  wire accept_ar_pref_c   = (st_q == ST_PREF_SPI) && !flush_i && !scrub_pend_q &&
                            s_axi_arvalid_i && !spi_mmio_busy_q;
  wire promote_pref_now_c = accept_ar_pref_c && (s_axi_araddr_i[22:5] == pref_line_q);
  wire dm_chk_spi_busy_c  = (st_q == ST_PREF_DM_CHK) && spi_sent_q && xip_ack_i && !spi_mmio_busy_q;

  always_comb begin : comb_xip_bsram
    logic wr_en_v;
    logic wr_way_v;

    data_rd_en_c = 1'b0;
    meta_rd_en_c = 1'b0;
    rd_widx_c    = {req_set_w, req_off_q};
    rd_set_c     = req_set_w;

    wr_en_v      = 1'b0;
    wr_way_v     = fill_way_q;
    wr_tag0_en_c = 1'b0;
    wr_tag1_en_c = 1'b0;
    wr_lru_en_c  = 1'b0;
    wr_widx_c    = {req_set_w, spi_beat_q};
    wr_set_c     = req_set_w;
    wr_tag_c     = 18'd0;
    wr_lru_c     = 1'b0;

    // Read Port (data BSRAM vs tag/LRU metadata BSRAM separated so burst beats never disturb tags!)
    unique case (st_q)
      ST_IDLE: begin
        if (!flush_i && !scrub_pend_q) begin
          if (s_axi_arvalid_i) begin
            data_rd_en_c = 1'b1;
            meta_rd_en_c = 1'b1;
            rd_widx_c    = {ar_set_w, s_axi_araddr_i[4:3]};
            rd_set_c     = ar_set_w;
          end else if (pref_pend_q && !spi_mmio_busy_q) begin
            meta_rd_en_c = 1'b1;
            rd_widx_c    = {pref_set_w, 2'd0};
            rd_set_c     = pref_set_w;
          end
        end
      end

      ST_LOOKUP: begin
        if (tag_hit_c && (req_len_q != 2'd0) && s_axi_rready_i) begin
          data_rd_en_c = 1'b1;
          rd_widx_c    = {req_set_w, req_off_q + 2'd1};
          rd_set_c     = req_set_w;
        end
      end

      ST_HIT_BURST: begin
        if (s_axi_rready_i && (req_beat_q < req_len_q)) begin
          data_rd_en_c = 1'b1;
          rd_widx_c    = {req_set_w, req_off_q + req_beat_q + 2'd1};
          rd_set_c     = req_set_w;
        end
      end

      ST_PREF_SPI: begin
        if (accept_ar_pref_c && (s_axi_araddr_i[22:5] != pref_line_q)) begin
          data_rd_en_c = 1'b1;
          meta_rd_en_c = 1'b1;
          rd_widx_c    = {ar_set_w, s_axi_araddr_i[4:3]};
          rd_set_c     = ar_set_w;
        end
      end

      ST_PREF_DM_CHK: begin
        if (!dm_chk_spi_busy_c && tag_hit_c && (pref_set_w != req_set_w) &&
            (req_len_q != 2'd0) && s_axi_rready_i) begin
          data_rd_en_c = 1'b1;
          rd_widx_c    = {req_set_w, req_off_q + 2'd1};
          rd_set_c     = req_set_w;
        end
      end

      ST_PREF_DM_HIT: begin
        if (s_axi_rready_i && (req_beat_q < req_len_q)) begin
          data_rd_en_c = 1'b1;
          rd_widx_c    = {req_set_w, req_off_q + req_beat_q + 2'd1};
          rd_set_c     = req_set_w;
        end
      end

      default: ;
    endcase

    // Data Write Port (committed from SPI ack)
    if ((st_q == ST_MISS_SPI) && spi_sent_q && xip_ack_i) begin
      wr_en_v   = 1'b1;
      wr_way_v  = fill_way_q;
      wr_widx_c = {req_set_w, spi_beat_q};
    end else if (((st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) &&
                 spi_sent_q && xip_ack_i && !spi_mmio_busy_q) begin
      if (!(((st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) && (pref_set_w == req_set_w))) begin
        wr_en_v   = 1'b1;
        wr_way_v  = pref_way_q;
        wr_widx_c = {pref_set_w, spi_beat_q};
      end
    end

    // Metadata (Tag + ValidEpoch + IsPref + LRU) Single Unified Write Port!
    if (st_q == ST_SCRUB) begin
      wr_set_c     = scrub_set_q;
      wr_tag_c     = 18'd0;
      wr_tag0_en_c = 1'b1;
      wr_tag1_en_c = 1'b1;
      wr_lru_en_c  = 1'b1;
      wr_lru_c     = 1'b0;
    end else if ((st_q == ST_MISS_SPI) && spi_sent_q && xip_ack_i) begin
      wr_set_c     = req_set_w;
      wr_tag_c     = (spi_beat_q == 2'd3) ? {gen_q, 1'b0, req_tag_w} : 18'd0;
      wr_tag0_en_c = !fill_way_q;
      wr_tag1_en_c =  fill_way_q;
      wr_lru_en_c  = (spi_beat_q == 2'd3);
      wr_lru_c     = ~fill_way_q;
    end else if (((st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) &&
                 spi_sent_q && xip_ack_i && !spi_mmio_busy_q) begin
      if (!(((st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT)) && (pref_set_w == req_set_w))) begin
        wr_set_c     = pref_set_w;
        wr_tag_c     = (spi_beat_q == 2'd3) ? {gen_q, !promote_pref_now_c, pref_tag_w} : 18'd0;
        wr_tag0_en_c = !pref_way_q;
        wr_tag1_en_c =  pref_way_q;
        wr_lru_en_c  = (spi_beat_q == 2'd3);
        wr_lru_c     = ~pref_way_q;
      end
    end else if (st_q == ST_LOOKUP) begin
      wr_set_c = req_set_w;
      if (tag_hit_c) begin
        wr_lru_en_c  = 1'b1;
        wr_lru_c     = ~hit_way_c;
        wr_tag_c     = {gen_q, 1'b0, req_tag_w};
        wr_tag0_en_c = was_pref_c && !hit_way_c;
        wr_tag1_en_c = was_pref_c &&  hit_way_c;
      end else begin
        wr_tag_c     = 18'd0;
        wr_tag0_en_c = !dm_vic_way_c;
        wr_tag1_en_c =  dm_vic_way_c;
      end
    end else if ((st_q == ST_PREF_CHK) && !pref_hit_c && !spi_mmio_busy_q) begin
      wr_set_c     = pref_set_w;
      wr_tag_c     = 18'd0;
      wr_tag0_en_c = !pf_vic_way_c;
      wr_tag1_en_c =  pf_vic_way_c;
    end else if ((st_q == ST_PREF_DM_CHK) && !dm_chk_spi_busy_c) begin
      wr_set_c = req_set_w;
      if (tag_hit_c && (pref_set_w != req_set_w)) begin
        wr_lru_en_c  = 1'b1;
        wr_lru_c     = ~hit_way_c;
        wr_tag_c     = {gen_q, 1'b0, req_tag_w};
        wr_tag0_en_c = was_pref_c && !hit_way_c;
        wr_tag1_en_c = was_pref_c &&  hit_way_c;
      end else begin
        wr_tag_c     = 18'd0;
        wr_tag0_en_c = !dm_vic_way_c;
        wr_tag1_en_c =  dm_vic_way_c;
      end
    end

    wr_w0_en_c = wr_en_v && !wr_way_v;
    wr_w1_en_c = wr_en_v &&  wr_way_v;
  end

  always_ff @(posedge clk_i) begin : ff_xip_w0_bsram
    if (wr_w0_en_c) begin
      w0_h0_mem[wr_widx_c] <= xip_dat_i[15:0];
      w0_h1_mem[wr_widx_c] <= xip_dat_i[31:16];
      w0_h2_mem[wr_widx_c] <= xip_dat_i[47:32];
      w0_h3_mem[wr_widx_c] <= xip_dat_i[63:48];
    end
    if (data_rd_en_c) begin
      rd0_h0_q <= w0_h0_mem[rd_widx_c];
      rd0_h1_q <= w0_h1_mem[rd_widx_c];
      rd0_h2_q <= w0_h2_mem[rd_widx_c];
      rd0_h3_q <= w0_h3_mem[rd_widx_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_xip_w1_bsram
    if (wr_w1_en_c) begin
      w1_h0_mem[wr_widx_c] <= xip_dat_i[15:0];
      w1_h1_mem[wr_widx_c] <= xip_dat_i[31:16];
      w1_h2_mem[wr_widx_c] <= xip_dat_i[47:32];
      w1_h3_mem[wr_widx_c] <= xip_dat_i[63:48];
    end
    if (data_rd_en_c) begin
      rd1_h0_q <= w1_h0_mem[rd_widx_c];
      rd1_h1_q <= w1_h1_mem[rd_widx_c];
      rd1_h2_q <= w1_h2_mem[rd_widx_c];
      rd1_h3_q <= w1_h3_mem[rd_widx_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_xip_tag0_bsram
    if (wr_tag0_en_c) tag0_mem[wr_set_c] <= wr_tag_c;
    if (meta_rd_en_c) rd_tag0_q          <= tag0_mem[rd_set_c];
  end

  always_ff @(posedge clk_i) begin : ff_xip_tag1_bsram
    if (wr_tag1_en_c) tag1_mem[wr_set_c] <= wr_tag_c;
    if (meta_rd_en_c) rd_tag1_q          <= tag1_mem[rd_set_c];
  end

  always_ff @(posedge clk_i) begin : ff_xip_lru_bsram
    if (wr_lru_en_c)  lru_mem[wr_set_c]  <= wr_lru_c;
    if (meta_rd_en_c) rd_lru_q           <= lru_mem[rd_set_c];
  end

  // =========================================================================
  // 5. Upstream AXI4 Read Outputs & Downstream SPI Flash Master Outputs
  // =========================================================================
  assign s_axi_arready_o = accept_ar_idle_c || accept_ar_pref_c;

  always_comb begin : comb_axi_r
    s_axi_rvalid_o = 1'b0;
    s_axi_rdata_o  = hit_way_c ? bsram_rdat1_w : bsram_rdat0_w;
    s_axi_rresp_o  = 2'b00; // OKAY
    s_axi_rlast_o  = 1'b1;
    s_axi_rid_o    = req_id_q;

    unique case (st_q)
      ST_LOOKUP: begin
        if (tag_hit_c) begin
          s_axi_rvalid_o = 1'b1;
          s_axi_rdata_o  = hit_way_c ? bsram_rdat1_w : bsram_rdat0_w;
          s_axi_rlast_o  = (req_len_q == 2'd0);
        end
      end
      ST_HIT_BURST: begin
        s_axi_rvalid_o = 1'b1;
        s_axi_rdata_o  = req_way_q ? bsram_rdat1_w : bsram_rdat0_w;
        s_axi_rlast_o  = (req_beat_q == req_len_q);
      end
      ST_MISS_RSP: begin
        s_axi_rvalid_o = 1'b1;
        s_axi_rdata_o  = fill_buf_q[req_off_q + req_beat_q];
        s_axi_rlast_o  = (req_beat_q == req_len_q);
      end
      ST_PREF_DM_CHK: begin
        if (!dm_chk_spi_busy_c && tag_hit_c && (pref_set_w != req_set_w)) begin
          s_axi_rvalid_o = 1'b1;
          s_axi_rdata_o  = hit_way_c ? bsram_rdat1_w : bsram_rdat0_w;
          s_axi_rlast_o  = (req_len_q == 2'd0);
        end
      end
      ST_PREF_DM_HIT: begin
        s_axi_rvalid_o = 1'b1;
        s_axi_rdata_o  = req_way_q ? bsram_rdat1_w : bsram_rdat0_w;
        s_axi_rlast_o  = (req_beat_q == req_len_q);
      end
      default: ;
    endcase
  end

  wire in_pref_spi_c   = (st_q == ST_PREF_SPI) || (st_q == ST_PREF_DM_CHK) || (st_q == ST_PREF_DM_HIT);
  wire do_pref_abort_c = (st_q == ST_PREF_ABORT) || (in_pref_spi_c && spi_mmio_busy_q);

  assign xip_we_o    = 1'b0;
  assign xip_abort_o = do_pref_abort_c;
  assign xip_cyc_o   = ((st_q == ST_MISS_SPI) || (in_pref_spi_c && !do_pref_abort_c)) && !do_pref_abort_c;
  assign xip_stb_o   = xip_cyc_o && !spi_sent_q;
  assign xip_adr_o   = (st_q == ST_MISS_SPI) ? {req_line_q, spi_beat_q, 3'b000}
                                             : {pref_line_q, spi_beat_q, 3'b000};

  // =========================================================================
  // 6. Sequential FSM, Per-Set LRU & 64-Bit PMU Update
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_xip_cache
    if (rst_i) begin
      st_q                <= ST_SCRUB;
      gen_q               <= 8'd1;
      scrub_set_q         <= {SET_W{1'b0}};
      scrub_pend_q        <= 1'b0;
      req_line_q          <= {LINE_W{1'b0}};
      req_off_q           <= 2'd0;
      req_len_q           <= 2'd0;
      req_beat_q          <= 2'd0;
      req_id_q            <= 2'd0;
      req_pending_q       <= 1'b0;
      req_way_q           <= 1'b0;
      fill_way_q          <= 1'b0;
      fill_buf_q[0]       <= 64'd0;
      fill_buf_q[1]       <= 64'd0;
      fill_buf_q[2]       <= 64'd0;
      fill_buf_q[3]       <= 64'd0;
      spi_beat_q          <= 2'd0;
      spi_sent_q          <= 1'b0;
      pref_pend_q         <= 1'b0;
      pref_line_q         <= {LINE_W{1'b0}};
      pref_way_q          <= 1'b0;
      pref_abort_for_dm_q <= 1'b0;
      spi_mmio_busy_q     <= 1'b0;
      pmu_hits_q          <= 64'd0;
      pmu_misses_q        <= 64'd0;
      pmu_pref_issued_q   <= 64'd0;
      pmu_pref_hits_q     <= 64'd0;
      wr_aw_seen_q        <= 1'b0;
      wr_w_seen_q         <= 1'b0;
      wr_bvalid_q         <= 1'b0;
    end else begin
      spi_mmio_busy_q <= spi_mmio_req_i || spi_mmio_active_i;

      // Write-channel SLVERR responder
      if (wr_bvalid_q) begin
        if (s_axi_bready_i) begin
          wr_bvalid_q  <= 1'b0;
          wr_aw_seen_q <= 1'b0;
          wr_w_seen_q  <= 1'b0;
        end
      end else begin
        logic aw_now_v, w_now_v;
        aw_now_v     = wr_aw_seen_q || (s_axi_awvalid_i && s_axi_awready_o);
        w_now_v      = wr_w_seen_q  || (s_axi_wvalid_i  && s_axi_wready_o);
        wr_aw_seen_q <= aw_now_v;
        wr_w_seen_q  <= w_now_v;
        if (aw_now_v && w_now_v) wr_bvalid_q <= 1'b1;
      end

      if (flush_i) begin
        pref_pend_q <= 1'b0;
        if (gen_q == 8'hFF) begin
          scrub_pend_q <= 1'b1;
        end else begin
          gen_q <= gen_q + 8'd1;
        end
      end

      if (clear_ctrs_i) begin
        pmu_hits_q        <= 64'd0;
        pmu_misses_q      <= 64'd0;
        pmu_pref_issued_q <= 64'd0;
        pmu_pref_hits_q   <= 64'd0;
      end

      unique case (st_q)
        ST_SCRUB: begin
          if (scrub_set_q == {SET_W{1'b1}}) begin
            scrub_set_q  <= {SET_W{1'b0}};
            scrub_pend_q <= 1'b0;
            gen_q        <= 8'd1;
            st_q         <= ST_IDLE;
          end else begin
            scrub_set_q <= scrub_set_q + SET_W'(1);
          end
        end

        ST_IDLE: begin
          spi_sent_q          <= 1'b0;
          pref_abort_for_dm_q <= 1'b0;
          if (scrub_pend_q || (flush_i && (gen_q == 8'hFF))) begin
            scrub_set_q  <= {SET_W{1'b0}};
            scrub_pend_q <= 1'b0;
            pref_pend_q  <= 1'b0;
            st_q         <= ST_SCRUB;
          end else if (!flush_i && s_axi_arvalid_i) begin
            req_line_q    <= s_axi_araddr_i[22:5];
            req_off_q     <= s_axi_araddr_i[4:3];
            req_len_q     <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q    <= 2'd0;
            req_id_q      <= s_axi_arid_i;
            req_pending_q <= 1'b1;
            st_q          <= ST_LOOKUP;
          end else if (!flush_i && pref_pend_q && !spi_mmio_busy_q) begin
            st_q <= ST_PREF_CHK;
          end else if (spi_mmio_busy_q) begin
            pref_pend_q <= 1'b0;
          end
        end

        ST_LOOKUP: begin
          if (tag_hit_c) begin
            req_way_q <= hit_way_c;
            if (!clear_ctrs_i) pmu_hits_q <= pmu_hits_q + 64'd1;
            if (was_pref_c) begin
              if (!clear_ctrs_i) pmu_pref_hits_q <= pmu_pref_hits_q + 64'd1;
              if (req_line_q != {LINE_W{1'b1}}) begin
                pref_pend_q <= 1'b1;
                pref_line_q <= req_line_q + LINE_W'(1);
              end
            end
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
          end else begin
            if (!clear_ctrs_i) pmu_misses_q <= pmu_misses_q + 64'd1;
            fill_way_q <= dm_vic_way_c;
            spi_beat_q <= 2'd0;
            spi_sent_q <= 1'b0;
            st_q       <= ST_MISS_SPI;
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

        ST_MISS_SPI: begin
          if (!spi_sent_q) begin
            spi_sent_q <= 1'b1;
          end else if (xip_ack_i) begin
            spi_sent_q             <= 1'b0;
            fill_buf_q[spi_beat_q] <= xip_dat_i;
            if (spi_beat_q == 2'd3) begin
              req_beat_q <= 2'd0;
              if (req_line_q != {LINE_W{1'b1}}) begin
                pref_pend_q <= 1'b1;
                pref_line_q <= req_line_q + LINE_W'(1);
              end
              st_q <= ST_MISS_RSP;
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
          pref_pend_q <= 1'b0;
          if (pref_hit_c || spi_mmio_busy_q) begin
            st_q <= ST_IDLE;
          end else begin
            if (!clear_ctrs_i) pmu_pref_issued_q <= pmu_pref_issued_q + 64'd1;
            pref_way_q <= pf_vic_way_c;
            spi_beat_q <= 2'd0;
            spi_sent_q <= 1'b0;
            st_q       <= ST_PREF_SPI;
          end
        end

        ST_PREF_SPI: begin
          if (spi_mmio_busy_q) begin
            spi_sent_q          <= 1'b0;
            pref_abort_for_dm_q <= 1'b0;
            st_q                <= ST_PREF_ABORT;
          end else if (accept_ar_pref_c) begin
            req_line_q    <= s_axi_araddr_i[22:5];
            req_off_q     <= s_axi_araddr_i[4:3];
            req_len_q     <= (s_axi_arlen_i[1:0] == 2'd3) ? 2'd3 : 2'd0;
            req_beat_q    <= 2'd0;
            req_id_q      <= s_axi_arid_i;
            req_pending_q <= 1'b1;
            if (s_axi_araddr_i[22:5] == pref_line_q) begin
              // IN-FLIGHT PREFETCH HIT! Promote seamlessly to ST_MISS_SPI!
              fill_way_q <= pref_way_q;
              if (!clear_ctrs_i) begin
                pmu_hits_q      <= pmu_hits_q + 64'd1;
                pmu_pref_hits_q <= pmu_pref_hits_q + 64'd1;
              end
              if (spi_sent_q && xip_ack_i) begin
                spi_sent_q             <= 1'b0;
                fill_buf_q[spi_beat_q] <= xip_dat_i;
                if (spi_beat_q == 2'd3) begin
                  if (pref_line_q != {LINE_W{1'b1}}) begin
                    pref_pend_q <= 1'b1;
                    pref_line_q <= pref_line_q + LINE_W'(1);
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
                fill_buf_q[spi_beat_q] <= xip_dat_i;
                if (spi_beat_q == 2'd3) begin
                  st_q <= ST_LOOKUP;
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
              fill_buf_q[spi_beat_q] <= xip_dat_i;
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
          if (spi_mmio_busy_q) begin
            spi_sent_q <= 1'b0;
          end else if (!spi_sent_q) begin
            spi_sent_q <= 1'b1;
          end else if (xip_ack_i) begin
            spi_sent_q             <= 1'b0;
            fill_buf_q[spi_beat_q] <= xip_dat_i;
            if (spi_beat_q == 2'd3) begin
              pref_done_now_v = 1'b1;
            end else begin
              spi_beat_q <= spi_beat_q + 2'd1;
            end
          end

          if (dm_chk_spi_busy_c) begin
            // Let SPI ack commit tag/LRU cleanly this cycle; evaluate demand hit next cycle!
            if (pref_done_now_v) st_q <= ST_LOOKUP;
          end else if (tag_hit_c && (pref_set_w != req_set_w)) begin
            req_way_q <= hit_way_c;
            if (!clear_ctrs_i) pmu_hits_q <= pmu_hits_q + 64'd1;
            if (was_pref_c && !clear_ctrs_i) begin
              pmu_pref_hits_q <= pmu_pref_hits_q + 64'd1;
            end
            if (s_axi_rready_i) begin
              if (req_len_q == 2'd0) begin
                req_pending_q <= 1'b0;
                st_q          <= spi_mmio_busy_q ? ST_PREF_ABORT
                               : pref_done_now_v ? ST_IDLE : ST_PREF_SPI;
              end else begin
                req_beat_q <= 2'd1;
                st_q       <= pref_done_now_v ? ST_HIT_BURST : ST_PREF_DM_HIT;
              end
            end else begin
              st_q <= pref_done_now_v ? ST_HIT_BURST : ST_PREF_DM_HIT;
            end
          end else begin
            if (!clear_ctrs_i) pmu_misses_q <= pmu_misses_q + 64'd1;
            fill_way_q          <= dm_vic_way_c;
            spi_beat_q          <= 2'd0;
            spi_sent_q          <= 1'b0;
            pref_abort_for_dm_q <= 1'b1;
            st_q                <= pref_done_now_v ? ST_MISS_SPI : ST_PREF_ABORT;
          end
        end

        ST_PREF_DM_HIT: begin
          logic pref_done_now_v;
          pref_done_now_v = 1'b0;
          if (!spi_mmio_busy_q) begin
            if (!spi_sent_q) begin
              spi_sent_q <= 1'b1;
            end else if (xip_ack_i) begin
              spi_sent_q             <= 1'b0;
              fill_buf_q[spi_beat_q] <= xip_dat_i;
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
              st_q          <= spi_mmio_busy_q ? ST_PREF_ABORT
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
          spi_sent_q <= 1'b0;
          if (!xip_busy_i) begin
            if (pref_abort_for_dm_q && req_pending_q) begin
              pref_abort_for_dm_q <= 1'b0;
              spi_beat_q          <= 2'd0;
              st_q                <= ST_MISS_SPI;
            end else begin
              st_q <= ST_IDLE;
            end
          end
        end

        default: st_q <= ST_IDLE;
      endcase
    end
  end

  assign pmu_hits_o        = pmu_hits_q;
  assign pmu_misses_o      = pmu_misses_q;
  assign pmu_pref_issued_o = pmu_pref_issued_q;
  assign pmu_pref_hits_o   = pmu_pref_hits_q;

endmodule : tang_xip_cache_prefetch

`default_nettype wire
`endif // TANG_XIP_CACHE_PREFETCH_SV_
