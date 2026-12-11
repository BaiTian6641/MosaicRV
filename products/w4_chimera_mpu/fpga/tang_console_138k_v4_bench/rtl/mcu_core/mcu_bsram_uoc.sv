// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_bsram_uoc.sv -- 2-Way Set-Associative BSRAM Generic Micro-Op Cache
// (`2048` Entries = `1024 sets x 2 ways`) for Canonical
// `mosaic_chimera_nano_mcu_fe` Decoded Output Streams.
//
// v4.3 Architecture:
//   * 2-way set-associative (`SETS = ENTRIES / 2 = 1024`, `WAYS = 2`) mapped
//     cleanly onto 12 x 18 Kb GW5A `SDPX9B` synchronous 1R1W BSRAM blocks
//     (6 banks per way x 2 ways, 1024 x 36b each = 108b/entry):
//       - Bank 0 (36b): {emitted_ir[31:0], eff_guest_len[3:0]}
//       - Bank 1 (36b): {decoded_aux32[31:0], mem_sz[3:0]}
//       - Bank 2 (36b): {gen[10:0], tag[21:0], is_mem, aux_sext64, is_vec128}
//   * Bijective ISA-agnostic folded index hash (`{pc[10] ^ pc[0], pc[9:1]}`) +
//     full 22-bit tag (`{pc[31:11], pc[0]}`):
//       - Utilizes 100% of all 1024 sets for BOTH 1-byte-aligned and
//         2-byte-aligned guest PCs (zero dead odd/even capacity!).
//       - Mathematically bijective over ALL 32 bits `pc[31:0]` (zero aliasing).
//   * Empty-way-first + 256-bit folded PLRU victim replacement: fills invalid
//     ways before evicting live entries and keeps hot loop ops resident.
//   * 1-cycle epoch/generation invalidation on `flush_i` (pack stage/commit/
//     invalidate, decode_epoch advance, or fence.i), with automatic dual-way
//     hardware tag-bank scrub on reset and generation wrap so stale uops are
//     mathematically impossible.
//   * Strictly ISA-agnostic (R01 == 0): caches ONLY generic decoded host
//     micro-ops emitted by unmodified `mosaic_chimera_nano_mcu_fe`.
//
// Zero $dlatch, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef MCU_BSRAM_UOC_SV_
`define MCU_BSRAM_UOC_SV_

`default_nettype none

module mcu_bsram_uoc #(
    parameter int unsigned ENTRIES = 2048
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

  localparam int unsigned SETS  = (ENTRIES <= 2) ? 1 : (ENTRIES / 2);
  localparam int unsigned IDX_W = (SETS <= 1) ? 1 : $clog2(SETS);
  localparam int unsigned TAG_W = 22;
  localparam int unsigned GEN_W = 11;

  // Bijective ISA-agnostic folded set index + complete 22-bit tag covering all of pc[31:0]:
  //   * idx = {pc[IDX_W] ^ pc[0], pc[IDX_W-1 : 1]}  (for SETS=1024, IDX_W=10: {pc[10]^pc[0], pc[9:1]})
  //   * tag = {pc[31 : IDX_W+1], pc[0]}             (for SETS=1024, IDX_W=10: {pc[31:11], pc[0]} = 22b)
  logic [IDX_W-1:0] rd_idx_c, wr_idx_c;
  logic [TAG_W-1:0] rd_tag_c, wr_tag_c;

  assign rd_idx_c = {rd_pc_i[IDX_W] ^ rd_pc_i[0], rd_pc_i[IDX_W-1:1]};
  assign wr_idx_c = {wr_pc_i[IDX_W] ^ wr_pc_i[0], wr_pc_i[IDX_W-1:1]};
  assign rd_tag_c = {rd_pc_i[31 -: (TAG_W - 1)], rd_pc_i[0]};
  assign wr_tag_c = {wr_pc_i[31 -: (TAG_W - 1)], wr_pc_i[0]};

  // Generation counter + reset/wrap hardware scrubber + 256b folded PLRU + empty-way miss tracker
  logic [GEN_W-1:0] gen_q;
  logic             scrub_busy_q;
  logic [IDX_W-1:0] scrub_idx_q;
  logic             rd_valid_q;
  logic [IDX_W-1:0] rd_idx_q;
  logic [TAG_W-1:0] rd_tag_q;

  logic [255:0]     plru_q;
  logic             miss_vic_v_q;
  logic [IDX_W-1:0] miss_vic_idx_q;
  logic             miss_vic_way_q;

  // Clean unreset synchronous 1R1W BSRAM arrays (2 ways x 3 banks x 1024 x 36b = 12 GW5A SDPX9B)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b0_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b1_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w0_b2_mem [0:SETS-1];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b0_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b1_mem [0:SETS-1];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] w1_b2_mem [0:SETS-1];

  logic [35:0] rd_w0_b0_q, rd_w0_b1_q, rd_w0_b2_q;
  logic [35:0] rd_w1_b0_q, rd_w1_b1_q, rd_w1_b2_q;

  logic             fill_ok_c;
  logic             wr_way_c;
  logic             w0_fill_c, w1_fill_c;
  logic             w0_b2_we_c, w1_b2_we_c;
  logic [IDX_W-1:0] b2_widx_c;
  logic [35:0]      b0_wdat_c, b1_wdat_c, b2_wdat_c;

  assign fill_ok_c  = wr_en_i && !scrub_busy_q && !flush_i;
  assign wr_way_c   = (miss_vic_v_q && (wr_idx_c == miss_vic_idx_q))
                    ? miss_vic_way_q : plru_q[wr_idx_c[7:0]];
  assign w0_fill_c  = fill_ok_c && !wr_way_c;
  assign w1_fill_c  = fill_ok_c &&  wr_way_c;
  assign b0_wdat_c  = {wr_ir_i, wr_len_i};
  assign b1_wdat_c  = {wr_aux32_i, wr_msz_i};
  assign w0_b2_we_c = scrub_busy_q ? 1'b1 : w0_fill_c;
  assign w1_b2_we_c = scrub_busy_q ? 1'b1 : w1_fill_c;
  assign b2_widx_c  = scrub_busy_q ? scrub_idx_q : wr_idx_c;
  assign b2_wdat_c  = scrub_busy_q ? 36'd0 : {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i};

  // Way 0 synchronous 1R1W BSRAM banks
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b0
    if (w0_fill_c)  w0_b0_mem[wr_idx_c]  <= b0_wdat_c;
    if (rd_en_i)    rd_w0_b0_q           <= w0_b0_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b1
    if (w0_fill_c)  w0_b1_mem[wr_idx_c]  <= b1_wdat_c;
    if (rd_en_i)    rd_w0_b1_q           <= w0_b1_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w0_b2
    if (w0_b2_we_c) w0_b2_mem[b2_widx_c] <= b2_wdat_c;
    if (rd_en_i)    rd_w0_b2_q           <= w0_b2_mem[rd_idx_c];
  end

  // Way 1 synchronous 1R1W BSRAM banks
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b0
    if (w1_fill_c)  w1_b0_mem[wr_idx_c]  <= b0_wdat_c;
    if (rd_en_i)    rd_w1_b0_q           <= w1_b0_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b1
    if (w1_fill_c)  w1_b1_mem[wr_idx_c]  <= b1_wdat_c;
    if (rd_en_i)    rd_w1_b1_q           <= w1_b1_mem[rd_idx_c];
  end
  always_ff @(posedge clk_i) begin : ff_uoc_w1_b2
    if (w1_b2_we_c) w1_b2_mem[b2_widx_c] <= b2_wdat_c;
    if (rd_en_i)    rd_w1_b2_q           <= w1_b2_mem[rd_idx_c];
  end

  // Hit evaluation across both ways
  wire w0_gen_ok_c = (rd_w0_b2_q[35:25] == gen_q);
  wire w1_gen_ok_c = (rd_w1_b2_q[35:25] == gen_q);
  wire w0_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w0_gen_ok_c && (rd_w0_b2_q[24:3] == rd_tag_q);
  wire w1_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w1_gen_ok_c && (rd_w1_b2_q[24:3] == rd_tag_q);
  wire any_hit_c   = w0_hit_c || w1_hit_c;

  always_ff @(posedge clk_i) begin : ff_uoc_ctl
    if (rst_i) begin
      gen_q          <= GEN_W'(1);
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= '0;
      rd_valid_q     <= 1'b0;
      rd_idx_q       <= '0;
      rd_tag_q       <= '0;
      plru_q         <= 256'd0;
      miss_vic_v_q   <= 1'b0;
      miss_vic_idx_q <= '0;
      miss_vic_way_q <= 1'b0;
    end else begin
      if (scrub_busy_q) begin
        if (scrub_idx_q == IDX_W'(SETS - 1)) begin
          scrub_busy_q <= 1'b0;
          scrub_idx_q  <= '0;
        end else begin
          scrub_idx_q <= scrub_idx_q + IDX_W'(1);
        end
        miss_vic_v_q <= 1'b0;
      end else if (flush_i) begin
        if (gen_q == {GEN_W{1'b1}}) begin
          gen_q        <= GEN_W'(1);
          scrub_busy_q <= 1'b1;
          scrub_idx_q  <= '0;
        end else begin
          gen_q <= gen_q + GEN_W'(1);
        end
        miss_vic_v_q <= 1'b0;
      end else begin
        // Update PLRU & miss victim tracker
        if (fill_ok_c) begin
          plru_q[wr_idx_c[7:0]] <= !wr_way_c;
          miss_vic_v_q          <= 1'b0;
        end else if (rd_valid_q) begin
          if (any_hit_c) begin
            plru_q[rd_idx_q[7:0]] <= w0_hit_c ? 1'b1 : 1'b0;
          end else begin
            // Record empty way first, else PLRU victim for upcoming cold fill
            miss_vic_v_q   <= 1'b1;
            miss_vic_idx_q <= rd_idx_q;
            miss_vic_way_q <= !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : plru_q[rd_idx_q[7:0]]);
          end
        end
      end

      if (rd_en_i) begin
        rd_idx_q   <= rd_idx_c;
        rd_tag_q   <= rd_tag_c;
        rd_valid_q <= !scrub_busy_q && !flush_i && !(fill_ok_c && (wr_idx_c == rd_idx_c));
      end else if (flush_i || scrub_busy_q) begin
        rd_valid_q <= 1'b0;
      end
    end
  end

  // Registered outputs & 2:1 way mux
  logic [35:0] sel_b0_c, sel_b1_c;
  logic [2:0]  sel_fl_c;
  logic [31:0] aux32_w;
  logic        sext64_w;

  assign sel_b0_c       = w1_hit_c ? rd_w1_b0_q      : rd_w0_b0_q;
  assign sel_b1_c       = w1_hit_c ? rd_w1_b1_q      : rd_w0_b1_q;
  assign sel_fl_c       = w1_hit_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];

  assign aux32_w        = sel_b1_c[35:4];
  assign sext64_w       = sel_fl_c[1];
  assign rd_ir_o        = sel_b0_c[35:4];
  assign rd_len_o       = sel_b0_c[3:0];
  assign rd_msz_o       = sel_b1_c[3:0];
  assign rd_is_mem_o    = sel_fl_c[2];
  assign rd_is_vec128_o = sel_fl_c[0];
  assign rd_aux64_o     = sext64_w ? {{32{aux32_w[31]}}, aux32_w} : {32'd0, aux32_w};
  assign rd_hit_o       = any_hit_c;
  assign scrub_busy_o   = scrub_busy_q;

endmodule : mcu_bsram_uoc

`default_nettype wire
`endif // MCU_BSRAM_UOC_SV_
