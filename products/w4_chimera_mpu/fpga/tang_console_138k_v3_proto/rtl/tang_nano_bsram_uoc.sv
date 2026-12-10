// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_nano_bsram_uoc.sv -- FPGA BSRAM Direct-Mapped Generic Micro-Op Cache
// for Canonical `mosaic_chimera_nano_mcu_fe` Decoded Output Streams.
//
// Architecture:
//   * 512-entry direct-mapped cache mapped cleanly onto 3 x 18 Kb GW5A
//     `SDPX9B` synchronous 1R1W BSRAM blocks (512 x 36b each = 108b/entry):
//       - Bank 0 (36b): {emitted_ir[31:0], eff_guest_len[3:0]}
//       - Bank 1 (36b): {decoded_aux32[31:0], mem_sz[3:0]}
//       - Bank 2 (36b): {gen[11:0], tag[18:0], is_mem, aux_sext64, is_vec128, 2'b0}
//   * < 50 soft FFs total (ZERO 64-way soft-FF CAM crossbar!).
//   * 1-cycle epoch/generation invalidation on `flush_i` (pack stage/commit/
//     invalidate, decode_epoch advance, or fence.i), with automatic 512-cycle
//     hardware tag-bank scrub on reset/soft-reset and generation wrap so stale
//     uops are mathematically impossible.
//   * Strictly ISA-agnostic (R01 == 0): caches ONLY generic decoded host
//     micro-ops emitted by unmodified `mosaic_chimera_nano_mcu_fe`.
//
// Zero $dlatch, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef TANG_NANO_BSRAM_UOC_SV_
`define TANG_NANO_BSRAM_UOC_SV_

`default_nettype none

module tang_nano_bsram_uoc #(
    parameter int unsigned ENTRIES = 512
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_i,

    // Synchronous 1-cycle lookup port
    input  logic        rd_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] rd_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Synchronous fill port (populated on cold frontend emit)
    input  logic        wr_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] wr_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] wr_ir_i,
    input  logic [3:0]  wr_len_i,
    input  logic [31:0] wr_aux32_i,
    input  logic [3:0]  wr_msz_i,
    input  logic        wr_is_mem_i,
    input  logic        wr_sext64_i,
    input  logic        wr_is_vec128_i,

    // Registered lookup outputs (valid 1 cycle after rd_en_i)
    output logic        rd_hit_o,
    output logic [31:0] rd_ir_o,
    output logic [3:0]  rd_len_o,
    output logic [63:0] rd_aux64_o,
    output logic [3:0]  rd_msz_o,
    output logic        rd_is_mem_o,
    output logic        rd_is_vec128_o,
    output logic        scrub_busy_o
);

  localparam int unsigned IDX_W = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES);
  localparam int unsigned TAG_W = 19;
  localparam int unsigned GEN_W = 12;

  // Extract index and 19-bit tag {pc[31:30], pc[IDX_W+16 : IDX_W]}
  logic [IDX_W-1:0] rd_idx_c, wr_idx_c;
  logic [TAG_W-1:0] rd_tag_c, wr_tag_c;

  assign rd_idx_c = rd_pc_i[IDX_W-1:0];
  assign wr_idx_c = wr_pc_i[IDX_W-1:0];
  assign rd_tag_c = {rd_pc_i[31:30], rd_pc_i[IDX_W +: (TAG_W - 2)]};
  assign wr_tag_c = {wr_pc_i[31:30], wr_pc_i[IDX_W +: (TAG_W - 2)]};

  // Generation counter + reset/wrap hardware tag-bank scrubber (~42 FFs total)
  logic [GEN_W-1:0] gen_q;
  logic             scrub_busy_q;
  logic [IDX_W-1:0] scrub_idx_q;
  logic             rd_valid_q;
  logic [TAG_W-1:0] rd_tag_q;

  // Clean unreset synchronous 1R1W BSRAM arrays (3 x GW5A SDPX9B = 512 x 36b)
  (* ram_style = "block" *) logic [35:0] uoc_b0_mem [0:ENTRIES-1];
  (* ram_style = "block" *) logic [35:0] uoc_b1_mem [0:ENTRIES-1];
  (* ram_style = "block" *) logic [35:0] uoc_b2_mem [0:ENTRIES-1];

  logic [35:0] rd_b0_q, rd_b1_q, rd_b2_q;

  logic             fill_ok_c;
  logic             b2_we_c;
  logic [IDX_W-1:0] b2_widx_c;
  logic [35:0]      b0_wdat_c, b1_wdat_c, b2_wdat_c;

  assign fill_ok_c = wr_en_i && !scrub_busy_q && !flush_i;
  assign b0_wdat_c = {wr_ir_i, wr_len_i};
  assign b1_wdat_c = {wr_aux32_i, wr_msz_i};
  assign b2_we_c   = scrub_busy_q ? 1'b1 : fill_ok_c;
  assign b2_widx_c = scrub_busy_q ? scrub_idx_q : wr_idx_c;
  assign b2_wdat_c = scrub_busy_q ? 36'd0 : {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i, 2'b00};

  always_ff @(posedge clk_i) begin : ff_uoc_b0
    if (fill_ok_c) uoc_b0_mem[wr_idx_c] <= b0_wdat_c;
    if (rd_en_i)   rd_b0_q              <= uoc_b0_mem[rd_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_uoc_b1
    if (fill_ok_c) uoc_b1_mem[wr_idx_c] <= b1_wdat_c;
    if (rd_en_i)   rd_b1_q              <= uoc_b1_mem[rd_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_uoc_b2
    if (b2_we_c) uoc_b2_mem[b2_widx_c] <= b2_wdat_c;
    if (rd_en_i) rd_b2_q               <= uoc_b2_mem[rd_idx_c];
  end

  always_ff @(posedge clk_i) begin : ff_uoc_ctl
    if (rst_i) begin
      gen_q        <= 12'd1;
      scrub_busy_q <= 1'b1;
      scrub_idx_q  <= '0;
      rd_valid_q   <= 1'b0;
      rd_tag_q     <= '0;
    end else begin
      if (scrub_busy_q) begin
        if (scrub_idx_q == IDX_W'(ENTRIES - 1)) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= '0;
        end else begin
          scrub_idx_q <= scrub_idx_q + IDX_W'(1);
        end
      end else if (flush_i) begin
        if (gen_q == {GEN_W{1'b1}}) begin
          gen_q        <= 12'd1;
          scrub_busy_q <= 1'b1;
          scrub_idx_q  <= '0;
        end else begin
          gen_q <= gen_q + 12'd1;
        end
      end

      if (rd_en_i) begin
        rd_tag_q   <= rd_tag_c;
        rd_valid_q <= !scrub_busy_q && !flush_i && !(fill_ok_c && (wr_idx_c == rd_idx_c));
      end else if (flush_i || scrub_busy_q) begin
        rd_valid_q <= 1'b0;
      end
    end
  end

  // Registered outputs & hit qualification
  logic [31:0] aux32_w;
  logic        sext64_w;

  assign aux32_w      = rd_b1_q[35:4];
  assign sext64_w     = rd_b2_q[3];
  assign rd_ir_o      = rd_b0_q[35:4];
  assign rd_len_o     = rd_b0_q[3:0];
  assign rd_msz_o     = rd_b1_q[3:0];
  assign rd_is_mem_o    = rd_b2_q[4];
  assign rd_is_vec128_o = rd_b2_q[2];
  assign rd_aux64_o     = sext64_w ? {{32{aux32_w[31]}}, aux32_w} : {32'd0, aux32_w};
  assign rd_hit_o       = rd_valid_q && !scrub_busy_q && !flush_i &&
                          (rd_b2_q[35:24] == gen_q) &&
                          (rd_b2_q[23:5]  == rd_tag_q);
  assign scrub_busy_o   = scrub_busy_q;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_uoc_ok_w = &{1'b0, rd_b2_q[1:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_nano_bsram_uoc

`default_nettype wire
`endif // TANG_NANO_BSRAM_UOC_SV_
