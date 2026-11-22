// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Post-MMU physically-indexed, physically-tagged 2-way
// set-associative L1 instruction cache (`SETS=64`, `WAYS=2`, `LINE_BYTES=64`,
// 8 KiB total). Uses 1-cycle synchronous tag and data SRAM reads for FPGA BRAM
// inference, supports single-cycle `fence_i_i` invalidation that poisons any
// in-flight refill so stale instructions cannot be installed, non-cacheable
// bypass preserving request size/address, and LRU replacement.

`default_nettype none
`resetall

module mosaic_icache #(
  parameter int unsigned SETS       = 64,
  parameter int unsigned WAYS       = 2,
  parameter int unsigned LINE_BYTES = 64,
  parameter int unsigned ADDR_WIDTH = 64,
  parameter int unsigned DATA_WIDTH = 64
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // Single-cycle instruction-cache invalidation (FENCE.I)
  input  logic                  fence_i_i,

  // Core fetch interface (`imem`-compatible)
  input  logic                  req_valid_i,
  output logic                  req_ready_o,
  input  logic [ADDR_WIDTH-1:0] req_addr_i,
  input  logic [2:0]            req_size_i,
  input  logic                  req_cacheable_i,
  input  logic                  req_cancel_i,

  output logic                  rsp_valid_o,
  input  logic                  rsp_ready_i,
  output logic [DATA_WIDTH-1:0] rsp_rdata_o,
  output logic                  rsp_fault_o,

  // Downstream memory master port
  output logic                  mem_req_valid_o,
  input  logic                  mem_req_ready_i,
  output logic [ADDR_WIDTH-1:0] mem_req_addr_o,
  output logic [2:0]            mem_req_size_o,

  input  logic                  mem_rsp_valid_i,
  output logic                  mem_rsp_ready_o,
  input  logic [DATA_WIDTH-1:0] mem_rsp_rdata_i,
  input  logic                  mem_rsp_fault_i,

  // Performance and observability counters
  output logic [31:0]           hit_ctr_o,
  output logic [31:0]           miss_ctr_o,
  output logic [31:0]           bypass_ctr_o,
  output logic [31:0]           fencei_ctr_o
);

  localparam int unsigned WORD_BYTES     = DATA_WIDTH / 8;
  localparam int unsigned WORD_BITS      = $clog2(WORD_BYTES);
  localparam int unsigned BEATS_PER_LINE = LINE_BYTES / WORD_BYTES;
  localparam int unsigned BEAT_BITS      = (BEATS_PER_LINE > 1) ? $clog2(BEATS_PER_LINE) : 1;
  localparam int unsigned OFFSET_BITS    = $clog2(LINE_BYTES);
  localparam int unsigned SET_BITS       = (SETS > 1) ? $clog2(SETS) : 1;
  localparam int unsigned TAG_BITS       = ADDR_WIDTH - OFFSET_BITS - SET_BITS;
  localparam int unsigned DATA_DEPTH     = SETS * BEATS_PER_LINE;
  localparam int unsigned RAM_ADDR_W     = SET_BITS + BEAT_BITS;

  localparam logic [2:0] ST_IDLE       = 3'd0;
  localparam logic [2:0] ST_LOOKUP     = 3'd1;
  localparam logic [2:0] ST_FILL_REQ   = 3'd2;
  localparam logic [2:0] ST_FILL_RSP   = 3'd3;
  localparam logic [2:0] ST_BYPASS_REQ = 3'd4;
  localparam logic [2:0] ST_BYPASS_RSP = 3'd5;
  localparam logic [2:0] ST_RESP       = 3'd6;

  localparam logic [2:0] MEM_SZ_DBL    = 3'd3;

  // Elaboration geometry checks
  if (WAYS != 2) begin : g_bad_ways
    mosaic_icache_invalid_ways u_bad_ways ();
  end
  if ((1 << WORD_BITS) != WORD_BYTES) begin : g_bad_word_bytes
    mosaic_icache_invalid_word_bytes u_bad_word_bytes ();
  end
  if ((1 << OFFSET_BITS) != LINE_BYTES) begin : g_bad_line_bytes
    mosaic_icache_invalid_line_bytes u_bad_line_bytes ();
  end
  if ((1 << SET_BITS) != SETS) begin : g_bad_sets
    mosaic_icache_invalid_sets u_bad_sets ();
  end
  if (TAG_BITS < 1) begin : g_bad_tag
    mosaic_icache_invalid_tag u_bad_tag ();
  end

  // Synchronous BRAM storage arrays (no reset so FPGA block RAM infers cleanly)
  (* ram_style = "block" *) logic [DATA_WIDTH-1:0] data_ram0 [0:DATA_DEPTH-1];
  (* ram_style = "block" *) logic [DATA_WIDTH-1:0] data_ram1 [0:DATA_DEPTH-1];
  (* ram_style = "block" *) logic [TAG_BITS-1:0]   tag_ram0  [0:SETS-1];
  (* ram_style = "block" *) logic [TAG_BITS-1:0]   tag_ram1  [0:SETS-1];

  // Valid and LRU metadata live in resettable registers for 1-cycle FENCE.I clear
  logic [SETS-1:0]       valid0_q;
  logic [SETS-1:0]       valid1_q;
  logic [SETS-1:0]       lru_q;

  // Registered BRAM read outputs
  logic [DATA_WIDTH-1:0] rd_data0_q;
  logic [DATA_WIDTH-1:0] rd_data1_q;
  logic [TAG_BITS-1:0]   rd_tag0_q;
  logic [TAG_BITS-1:0]   rd_tag1_q;
  logic                  rd_valid0_q;
  logic                  rd_valid1_q;
  logic                  rd_lru_q;

  // Control FSM and request context
  logic [2:0]            state_q;
  logic [ADDR_WIDTH-1:0] req_addr_q;
  logic [2:0]            req_size_q;
  logic [BEAT_BITS-1:0]  beat_q;
  logic                  fill_way_q;
  logic                  poison_q;
  logic                  cancel_q;
  logic [DATA_WIDTH-1:0] rsp_data_q;
  logic                  rsp_fault_q;

  // Counters
  logic [31:0]           hit_ctr_q;
  logic [31:0]           miss_ctr_q;
  logic [31:0]           bypass_ctr_q;
  logic [31:0]           fencei_ctr_q;

  // Address decode (combinational)
  logic [SET_BITS-1:0]   in_set_c;
  logic [BEAT_BITS-1:0]  in_beat_c;
  logic [RAM_ADDR_W-1:0] in_word_addr_c;

  logic [TAG_BITS-1:0]   lat_tag_c;
  logic [SET_BITS-1:0]   lat_set_c;
  logic [BEAT_BITS-1:0]  lat_beat_c;
  logic [RAM_ADDR_W-1:0] fill_word_addr_c;

  assign in_set_c       = req_addr_i[OFFSET_BITS +: SET_BITS];
  assign in_beat_c      = req_addr_i[WORD_BITS +: BEAT_BITS];
  assign in_word_addr_c = {in_set_c, in_beat_c};

  assign lat_tag_c        = req_addr_q[OFFSET_BITS + SET_BITS +: TAG_BITS];
  assign lat_set_c        = req_addr_q[OFFSET_BITS +: SET_BITS];
  assign lat_beat_c       = req_addr_q[WORD_BITS +: BEAT_BITS];
  assign fill_word_addr_c = {lat_set_c, beat_q};

  // Request acceptance and hit comparison
  logic accept_c;
  logic cache_accept_c;
  logic way0_hit_c;
  logic way1_hit_c;
  logic hit_c;
  logic victim_way_c;

`ifdef MOSAIC_ICACHE_MUTANT_STALE_FENCEI
  localparam logic FENCE_POISON_EN = 1'b0;
`else
  localparam logic FENCE_POISON_EN = 1'b1;
`endif

  assign req_ready_o    = (state_q == ST_IDLE) && !fence_i_i && !req_cancel_i;
  assign accept_c       = req_valid_i && req_ready_o;
  assign cache_accept_c = accept_c && req_cacheable_i;

  always_comb begin : comb_hit_victim
    way0_hit_c   = rd_valid0_q && (rd_tag0_q == lat_tag_c);
    way1_hit_c   = rd_valid1_q && (rd_tag1_q == lat_tag_c);
    hit_c        = !(fence_i_i && FENCE_POISON_EN) && !poison_q && !cancel_q && !req_cancel_i &&
                   (way0_hit_c || way1_hit_c);
    victim_way_c = rd_lru_q;
    if (!rd_valid0_q) begin
      victim_way_c = 1'b0;
    end else if (!rd_valid1_q) begin
      victim_way_c = 1'b1;
    end
  end

  // Fill write enables (active only on valid, non-faulted, non-poisoned beat)
  logic fill_beat_ok_c;
  logic data_wr_en0_c;
  logic data_wr_en1_c;
  logic line_install_c;
  logic tag_wr_en0_c;
  logic tag_wr_en1_c;

  always_comb begin : comb_fill_en
    fill_beat_ok_c = (state_q == ST_FILL_RSP) && mem_rsp_valid_i && !mem_rsp_fault_i &&
                     !(poison_q && FENCE_POISON_EN) &&
                     !(fence_i_i && FENCE_POISON_EN) &&
                     !cancel_q && !req_cancel_i;
    data_wr_en0_c  = fill_beat_ok_c && !fill_way_q;
    data_wr_en1_c  = fill_beat_ok_c && fill_way_q;
    line_install_c = fill_beat_ok_c && (beat_q == {BEAT_BITS{1'b1}});
    tag_wr_en0_c   = line_install_c && !fill_way_q;
    tag_wr_en1_c   = line_install_c && fill_way_q;
  end

  // Synchronous BRAM read/write block (no reset on storage arrays)
  always_ff @(posedge clk) begin
    if (cache_accept_c) begin
      rd_data0_q <= data_ram0[in_word_addr_c];
      rd_data1_q <= data_ram1[in_word_addr_c];
      rd_tag0_q  <= tag_ram0[in_set_c];
      rd_tag1_q  <= tag_ram1[in_set_c];
    end
    if (data_wr_en0_c) begin
      data_ram0[fill_word_addr_c] <= mem_rsp_rdata_i;
    end
    if (data_wr_en1_c) begin
      data_ram1[fill_word_addr_c] <= mem_rsp_rdata_i;
    end
    if (tag_wr_en0_c) begin
      tag_ram0[lat_set_c] <= lat_tag_c;
    end
    if (tag_wr_en1_c) begin
      tag_ram1[lat_set_c] <= lat_tag_c;
    end
  end

  // Core response outputs
  always_comb begin : comb_rsp_out
    rsp_valid_o = 1'b0;
    rsp_rdata_o = {DATA_WIDTH{1'b0}};
    rsp_fault_o = 1'b0;
    if (state_q == ST_RESP) begin
      rsp_valid_o = !cancel_q && !req_cancel_i;
      rsp_rdata_o = rsp_data_q;
      rsp_fault_o = rsp_fault_q;
    end else if ((state_q == ST_LOOKUP) && hit_c) begin
      rsp_valid_o = 1'b1;
      rsp_rdata_o = way0_hit_c ? rd_data0_q : rd_data1_q;
      rsp_fault_o = 1'b0;
    end
  end

  // Downstream memory master outputs
  always_comb begin : comb_mem_out
    mem_req_valid_o = 1'b0;
    mem_req_addr_o  = {ADDR_WIDTH{1'b0}};
    mem_req_size_o  = MEM_SZ_DBL;
    mem_rsp_ready_o = 1'b0;

    if (state_q == ST_FILL_REQ) begin
      mem_req_valid_o = 1'b1;
      mem_req_addr_o  = {lat_tag_c, lat_set_c, beat_q, {WORD_BITS{1'b0}}};
      mem_req_size_o  = MEM_SZ_DBL;
    end else if (state_q == ST_BYPASS_REQ) begin
      mem_req_valid_o = 1'b1;
      mem_req_addr_o  = req_addr_q;
      mem_req_size_o  = req_size_q;
    end

    if ((state_q == ST_FILL_RSP) || (state_q == ST_BYPASS_RSP)) begin
      mem_rsp_ready_o = 1'b1;
    end
  end

  assign hit_ctr_o    = hit_ctr_q;
  assign miss_ctr_o   = miss_ctr_q;
  assign bypass_ctr_o = bypass_ctr_q;
  assign fencei_ctr_o = fencei_ctr_q;

  // Control FSM and resettable metadata
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state_q      <= ST_IDLE;
      req_addr_q   <= {ADDR_WIDTH{1'b0}};
      req_size_q   <= 3'd0;
      beat_q       <= {BEAT_BITS{1'b0}};
      fill_way_q   <= 1'b0;
      poison_q     <= 1'b0;
      cancel_q     <= 1'b0;
      rsp_data_q   <= {DATA_WIDTH{1'b0}};
      rsp_fault_q  <= 1'b0;
      rd_valid0_q  <= 1'b0;
      rd_valid1_q  <= 1'b0;
      rd_lru_q     <= 1'b0;
      valid0_q     <= {SETS{1'b0}};
      valid1_q     <= {SETS{1'b0}};
      lru_q        <= {SETS{1'b0}};
      hit_ctr_q    <= 32'd0;
      miss_ctr_q   <= 32'd0;
      bypass_ctr_q <= 32'd0;
      fencei_ctr_q <= 32'd0;
    end else begin
      // FENCE.I invalidation (poisoning any in-flight miss fill)
      if (fence_i_i) begin
        fencei_ctr_q <= fencei_ctr_q + 32'd1;
`ifndef MOSAIC_ICACHE_MUTANT_STALE_FENCEI
        valid0_q    <= {SETS{1'b0}};
        valid1_q    <= {SETS{1'b0}};
        lru_q       <= {SETS{1'b0}};
        rd_valid0_q <= 1'b0;
        rd_valid1_q <= 1'b0;
        if (state_q != ST_IDLE) begin
          poison_q <= 1'b1;
        end
`endif
      end

      // Latch request cancellation while active
      if ((state_q != ST_IDLE) && req_cancel_i) begin
        cancel_q <= 1'b1;
      end

      case (state_q)
        ST_IDLE: begin
          poison_q <= 1'b0;
          cancel_q <= 1'b0;
          if (accept_c) begin
            req_addr_q <= req_addr_i;
            req_size_q <= req_size_i;
            beat_q     <= {BEAT_BITS{1'b0}};
            rsp_data_q <= {DATA_WIDTH{1'b0}};
            rsp_fault_q <= 1'b0;
            if (req_cacheable_i) begin
              rd_valid0_q <= fence_i_i ? 1'b0 : valid0_q[in_set_c];
              rd_valid1_q <= fence_i_i ? 1'b0 : valid1_q[in_set_c];
              rd_lru_q    <= lru_q[in_set_c];
              state_q     <= ST_LOOKUP;
            end else begin
              bypass_ctr_q <= bypass_ctr_q + 32'd1;
              state_q      <= ST_BYPASS_REQ;
            end
          end
        end

        ST_LOOKUP: begin
          if (cancel_q || req_cancel_i) begin
            state_q  <= ST_IDLE;
            cancel_q <= 1'b0;
            poison_q <= 1'b0;
          end else if (hit_c) begin
            hit_ctr_q <= hit_ctr_q + 32'd1;
            if (!fence_i_i) begin
              lru_q[lat_set_c] <= way0_hit_c ? 1'b1 : 1'b0;
            end
            if (rsp_ready_i) begin
              state_q <= ST_IDLE;
            end else begin
              rsp_data_q  <= way0_hit_c ? rd_data0_q : rd_data1_q;
              rsp_fault_q <= 1'b0;
              state_q     <= ST_RESP;
            end
          end else begin
            miss_ctr_q <= miss_ctr_q + 32'd1;
            fill_way_q <= victim_way_c;
            beat_q     <= {BEAT_BITS{1'b0}};
            state_q    <= ST_FILL_REQ;
          end
        end

        ST_FILL_REQ: begin
          if (mem_req_ready_i) begin
            state_q <= ST_FILL_RSP;
          end
        end

        ST_FILL_RSP: begin
          if (mem_rsp_valid_i) begin
            if (cancel_q || req_cancel_i) begin
              state_q  <= ST_IDLE;
              cancel_q <= 1'b0;
              poison_q <= 1'b0;
            end else if (mem_rsp_fault_i) begin
              rsp_data_q  <= {DATA_WIDTH{1'b0}};
              rsp_fault_q <= 1'b1;
              state_q     <= ST_RESP;
            end else begin
              if (beat_q == lat_beat_c) begin
                rsp_data_q  <= mem_rsp_rdata_i;
                rsp_fault_q <= 1'b0;
              end
              if (beat_q == {BEAT_BITS{1'b1}}) begin
                if (line_install_c) begin
                  if (!fill_way_q) begin
                    valid0_q[lat_set_c] <= 1'b1;
                  end else begin
                    valid1_q[lat_set_c] <= 1'b1;
                  end
                  lru_q[lat_set_c] <= ~fill_way_q;
                end
                state_q <= ST_RESP;
              end else begin
                beat_q  <= beat_q + {{(BEAT_BITS-1){1'b0}}, 1'b1};
                state_q <= ST_FILL_REQ;
              end
            end
          end
        end

        ST_BYPASS_REQ: begin
          if (mem_req_ready_i) begin
            state_q <= ST_BYPASS_RSP;
          end
        end

        ST_BYPASS_RSP: begin
          if (mem_rsp_valid_i) begin
            if (cancel_q || req_cancel_i) begin
              state_q  <= ST_IDLE;
              cancel_q <= 1'b0;
              poison_q <= 1'b0;
            end else begin
              rsp_data_q  <= mem_rsp_rdata_i;
              rsp_fault_q <= mem_rsp_fault_i;
              state_q     <= ST_RESP;
            end
          end
        end

        ST_RESP: begin
          if (cancel_q || req_cancel_i || rsp_ready_i) begin
            state_q  <= ST_IDLE;
            cancel_q <= 1'b0;
            poison_q <= 1'b0;
          end
        end

        default: begin
          state_q  <= ST_IDLE;
          cancel_q <= 1'b0;
          poison_q <= 1'b0;
        end
      endcase
    end
  end

endmodule

`resetall
