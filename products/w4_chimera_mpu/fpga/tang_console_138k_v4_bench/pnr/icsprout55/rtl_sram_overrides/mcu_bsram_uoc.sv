// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_bsram_uoc.sv (ICsprout55 55nm Hard-SRAM Override)
//
// 100% port-compatible hard-SRAM binding for 2-Way 2048-Entry Paired Micro-Op
// Cache (`1024 sets x 2 ways x 180b = 45 KiB`):
//   * Each way (`1024 x 180b`) packed cleanly into `2` depth banks (`idx[9]`)
//     x `3` 64-bit bit-masked `ics55_ecos_sram_512x64_m4` slices (`192b` raw)
//     = `6` macros/way -> **`12 x ics55_ecos_sram_512x64_m4`** total:
//       - Slice 0 (`64b`): `{b2[27:0], b0[35:0]}`  (Slot 0 IR/len + Tag/flags)
//       - Slice 1 (`64b`): `{12'd0, b4[35:28], b2[35:28], b1[35:0]}`
//       - Slice 2 (`64b`): `{b4[27:0], b3[35:0]}`  (Slot 1 paired IR/aux/flags)
//   * Uses per-bit `WEB` masking so `fill_ok_c`, `patch_ok_c`, `scrub_busy_q`,
//     and `pair_ok_c` update only their exact field bits without disturbing
//     sibling fields, while `hold_q` keeps Q 100% stall-safe.
//   * On rare same-way/same-bank write-vs-read collisions, write takes priority
//     and that single way is cleanly masked (`w*_clash_q`) to a safe miss.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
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
    input  logic        sram_sleep_en_i,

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

    // Dynamic 2-Wide Paired Super-Entry Fill Port
    input  logic        pair_wr_en_i,
    input  logic [9:0]  pair_wr_idx_i,
    input  logic        pair_wr_way_i,
    input  logic [31:0] pair_wr_ir_i,
    input  logic [3:0]  pair_wr_len_i,
    input  logic [31:0] pair_wr_aux32_i,
    input  logic        pair_wr_sext64_i,
    input  logic        pair_wr_msz0_i,
    input  logic        pair_wr_is_mem_i,

    // In-Place Aux32 Patch Port
    input  logic        aux_patch_en_i  = 1'b0,
    input  logic [9:0]  aux_patch_idx_i = 10'd0,
    input  logic        aux_patch_way_i = 1'b0,
    input  logic [31:0] aux_patch_dat_i = 32'd0,

    // Registered lookup outputs
    output logic        rd_hit_o,
    output logic [9:0]  rd_hit_idx_o,
    output logic        rd_hit_way_o,
    output logic [31:0] rd_ir_o,
    output logic [3:0]  rd_len_o,
    output logic [63:0] rd_aux64_o,
    output logic [3:0]  rd_msz_o,
    output logic        rd_is_mem_o,
    output logic        rd_is_vec128_o,
    output logic        rd_p2_valid_o,
    output logic [31:0] rd_p2_ir_o,
    output logic [3:0]  rd_p2_len_o,
    output logic [63:0] rd_p2_aux64_o,
    output logic        rd_p2_msz0_o,
    output logic        rd_p2_is_mem_o,
    output logic        scrub_busy_o
);

  localparam int unsigned SETS  = (ENTRIES <= 2) ? 1 : (ENTRIES / 2);
  localparam int unsigned IDX_W = (SETS <= 1) ? 1 : $clog2(SETS);
  localparam int unsigned TAG_W = 22;
  localparam int unsigned GEN_W = 11;

  logic [IDX_W-1:0] rd_idx_c, wr_idx_c;
  logic [TAG_W-1:0] rd_tag_c, wr_tag_c;

  assign rd_idx_c = {rd_pc_i[IDX_W] ^ rd_pc_i[0], rd_pc_i[IDX_W-1:1]};
  assign wr_idx_c = {wr_pc_i[IDX_W] ^ wr_pc_i[0], wr_pc_i[IDX_W-1:1]};
  assign rd_tag_c = {rd_pc_i[31 -: (TAG_W - 1)], rd_pc_i[0]};
  assign wr_tag_c = {wr_pc_i[31 -: (TAG_W - 1)], wr_pc_i[0]};

  logic [GEN_W-1:0] gen_q;
  logic             scrub_busy_q;
  logic [IDX_W-1:0] scrub_idx_q;
  logic             rd_valid_q;
  logic             rd_p2_clash_q;
  logic [1:0]       way_rd_clash_q;
  logic [IDX_W-1:0] rd_idx_q;
  logic [TAG_W-1:0] rd_tag_q;

  logic [255:0]     plru_q;
  logic             miss_vic_v_q;
  logic [IDX_W-1:0] miss_vic_idx_q;
  logic             miss_vic_way_q;

  logic             fill_ok_c, pair_ok_c, patch_ok_c;
  logic             wr_way_c;
  logic             w0_fill_c, w1_fill_c;
  logic             w0_b1_we_c, w1_b1_we_c;
  logic             w0_b2_we_c, w1_b2_we_c;
  logic             w0_b3_we_c, w1_b3_we_c, w0_b4_we_c, w1_b4_we_c;
  logic [IDX_W-1:0] b1_widx_c, b4_widx_c, pair_idx_c;
  logic [35:0]      b0_wdat_c, b1_wdat_c, b2_wdat_c, b3_wdat_c, b4_wdat_c;

  wire uoc_rd_ok_c = rd_en_i && !sram_sleep_en_i;
  assign fill_ok_c  = wr_en_i && !sram_sleep_en_i && !scrub_busy_q && !flush_i;
  assign pair_ok_c  = pair_wr_en_i && !sram_sleep_en_i && !fill_ok_c && !scrub_busy_q && !flush_i;
  // Note: pair_ok_c and patch_ok_c are mutually exclusive with fill_ok_c; prioritize patch over pair if both ever asserted
  assign patch_ok_c = aux_patch_en_i && !sram_sleep_en_i && !fill_ok_c && !scrub_busy_q && !flush_i;
  assign pair_idx_c = pair_wr_idx_i[IDX_W-1:0];
  assign wr_way_c   = (miss_vic_v_q && (wr_idx_c == miss_vic_idx_q))
                    ? miss_vic_way_q : plru_q[wr_idx_c[7:0]];
  assign w0_fill_c  = fill_ok_c && !wr_way_c;
  assign w1_fill_c  = fill_ok_c &&  wr_way_c;
  assign w0_b1_we_c = w0_fill_c || (patch_ok_c && !aux_patch_way_i);
  assign w1_b1_we_c = w1_fill_c || (patch_ok_c &&  aux_patch_way_i);
  assign b1_widx_c  = fill_ok_c ? wr_idx_c : aux_patch_idx_i[IDX_W-1:0];
  assign b0_wdat_c  = {wr_ir_i, wr_len_i};
  assign b1_wdat_c  = fill_ok_c ? {wr_aux32_i, wr_msz_i} : {aux_patch_dat_i, 4'd0};
  assign w0_b2_we_c = scrub_busy_q ? 1'b1 : w0_fill_c;
  assign w1_b2_we_c = scrub_busy_q ? 1'b1 : w1_fill_c;
  assign b2_wdat_c  = scrub_busy_q ? 36'd0 : {gen_q, wr_tag_c, wr_is_mem_i, wr_sext64_i, wr_is_vec128_i};

  assign w0_b3_we_c = pair_ok_c && !patch_ok_c && !pair_wr_way_i;
  assign w1_b3_we_c = pair_ok_c && !patch_ok_c &&  pair_wr_way_i;
  assign w0_b4_we_c = w0_fill_c || w0_b3_we_c;
  assign w1_b4_we_c = w1_fill_c || w1_b3_we_c;
  assign b4_widx_c  = fill_ok_c ? wr_idx_c : pair_idx_c;
  assign b3_wdat_c  = {pair_wr_ir_i, pair_wr_len_i};
  assign b4_wdat_c  = fill_ok_c ? 36'd0 : {pair_wr_aux32_i, 1'b1, pair_wr_sext64_i, pair_wr_msz0_i, pair_wr_is_mem_i};

  // Per-way unified write address, enables, and bit masks across 3 x 64b slices:
  //   Slice 0: [35:0]=b0, [63:36]=b2[27:0]
  //   Slice 1: [35:0]=b1, [43:36]=b2[35:28], [51:44]=b4[35:28], [63:52]=0
  //   Slice 2: [35:0]=b3, [63:36]=b4[27:0]
  logic [1:0]  w_s0_we_c, w_s1_we_c, w_s2_we_c;
  logic [63:0] w_s0_wm_c [0:1], w_s1_wm_c [0:1], w_s2_wm_c [0:1];
  logic [9:0]  w_widx_c  [0:1];
  logic [1:0]  w_any_wr_clash_c;

  wire [63:0] s0_wdat_c = {b2_wdat_c[27:0], b0_wdat_c};
  wire [63:0] s1_wdat_c = {12'd0, b4_wdat_c[35:28], b2_wdat_c[35:28], b1_wdat_c};
  wire [63:0] s2_wdat_c = {b4_wdat_c[27:0], b3_wdat_c};

  always_comb begin : comb_uoc_way_ctrl
    // Way 0
    w_s0_we_c[0] = w0_fill_c || w0_b2_we_c;
    w_s0_wm_c[0] = {{28{w0_b2_we_c}}, {36{w0_fill_c}}};
    w_s1_we_c[0] = w0_b1_we_c || w0_b2_we_c || w0_b4_we_c;
    w_s1_wm_c[0] = {12'd0, {8{w0_b4_we_c}}, {8{w0_b2_we_c}}, {36{w0_b1_we_c}}};
    w_s2_we_c[0] = w0_b3_we_c || w0_b4_we_c;
    w_s2_wm_c[0] = {{28{w0_b4_we_c}}, {36{w0_b3_we_c}}};
    w_widx_c[0]  = scrub_busy_q ? 10'(scrub_idx_q)
                 : w0_fill_c    ? 10'(wr_idx_c)
                 : w0_b1_we_c   ? 10'(b1_widx_c)
                                : 10'(b4_widx_c);

    // Way 1
    w_s0_we_c[1] = w1_fill_c || w1_b2_we_c;
    w_s0_wm_c[1] = {{28{w1_b2_we_c}}, {36{w1_fill_c}}};
    w_s1_we_c[1] = w1_b1_we_c || w1_b2_we_c || w1_b4_we_c;
    w_s1_wm_c[1] = {12'd0, {8{w1_b4_we_c}}, {8{w1_b2_we_c}}, {36{w1_b1_we_c}}};
    w_s2_we_c[1] = w1_b3_we_c || w1_b4_we_c;
    w_s2_wm_c[1] = {{28{w1_b4_we_c}}, {36{w1_b3_we_c}}};
    w_widx_c[1]  = scrub_busy_q ? 10'(scrub_idx_q)
                 : w1_fill_c    ? 10'(wr_idx_c)
                 : w1_b1_we_c   ? 10'(b1_widx_c)
                                : 10'(b4_widx_c);

    // Track 1RW same-bank write conflict against lookup on Way 0/1
    w_any_wr_clash_c[0] = (w_s0_we_c[0] || w_s1_we_c[0] || w_s2_we_c[0]) && (w_widx_c[0][9] == rd_idx_c[9]);
    w_any_wr_clash_c[1] = (w_s0_we_c[1] || w_s1_we_c[1] || w_s2_we_c[1]) && (w_widx_c[1][9] == rd_idx_c[9]);
  end

  // 2 Ways x 2 Depth Banks (512 each) x 3 Slices (64b each) = 12 x `ics55_ecos_sram_512x64_m4`
  logic [63:0] way_s0_q [0:1][0:1];
  logic [63:0] way_s1_q [0:1][0:1];
  logic [63:0] way_s2_q [0:1][0:1];

  genvar gw, gd;
  generate
    for (gw = 0; gw < 2; gw = gw + 1) begin : g_uoc_way
      for (gd = 0; gd < 2; gd = gd + 1) begin : g_uoc_bank
        wire rd_sel_c = uoc_rd_ok_c && (rd_idx_c[9] == gd[0]);
        wire wr_sel_c = (w_widx_c[gw][9] == gd[0]);

        ics55_sram_1rw_512x64_hold u_s0 (
            .clk_i     (clk_i),
            .rst_i     (rst_i),
            .we_i      (w_s0_we_c[gw] && wr_sel_c),
            .wbit_en_i (w_s0_wm_c[gw]),
            .waddr_i   (w_widx_c[gw][8:0]),
            .wdata_i   (s0_wdat_c),
            .re_i      (rd_sel_c),
            .raddr_i   (rd_idx_c[8:0]),
            .rdata_o   (way_s0_q[gw][gd])
        );
        ics55_sram_1rw_512x64_hold u_s1 (
            .clk_i     (clk_i),
            .rst_i     (rst_i),
            .we_i      (w_s1_we_c[gw] && wr_sel_c),
            .wbit_en_i (w_s1_wm_c[gw]),
            .waddr_i   (w_widx_c[gw][8:0]),
            .wdata_i   (s1_wdat_c),
            .re_i      (rd_sel_c),
            .raddr_i   (rd_idx_c[8:0]),
            .rdata_o   (way_s1_q[gw][gd])
        );
        ics55_sram_1rw_512x64_hold u_s2 (
            .clk_i     (clk_i),
            .rst_i     (rst_i),
            .we_i      (w_s2_we_c[gw] && wr_sel_c),
            .wbit_en_i (w_s2_wm_c[gw]),
            .waddr_i   (w_widx_c[gw][8:0]),
            .wdata_i   (s2_wdat_c),
            .re_i      (rd_sel_c),
            .raddr_i   (rd_idx_c[8:0]),
            .rdata_o   (way_s2_q[gw][gd])
        );
      end
    end
  endgenerate

  // Unpack selected depth bank for Way 0 & Way 1
  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] w0_s0_c = way_s0_q[0][rd_idx_q[9]];
  wire [63:0] w0_s1_c = way_s1_q[0][rd_idx_q[9]];
  wire [63:0] w0_s2_c = way_s2_q[0][rd_idx_q[9]];
  wire [63:0] w1_s0_c = way_s0_q[1][rd_idx_q[9]];
  wire [63:0] w1_s1_c = way_s1_q[1][rd_idx_q[9]];
  wire [63:0] w1_s2_c = way_s2_q[1][rd_idx_q[9]];
  /* verilator lint_on UNUSEDSIGNAL */

  wire [35:0] rd_w0_b0_q = w0_s0_c[35:0];
  wire [35:0] rd_w0_b1_q = w0_s1_c[35:0];
  wire [35:0] rd_w0_b2_q = {w0_s1_c[43:36], w0_s0_c[63:36]};
  wire [35:0] rd_w0_b3_q = w0_s2_c[35:0];
  wire [35:0] rd_w0_b4_q = {w0_s1_c[51:44], w0_s2_c[63:36]};

  wire [35:0] rd_w1_b0_q = w1_s0_c[35:0];
  wire [35:0] rd_w1_b1_q = w1_s1_c[35:0];
  wire [35:0] rd_w1_b2_q = {w1_s1_c[43:36], w1_s0_c[63:36]};
  wire [35:0] rd_w1_b3_q = w1_s2_c[35:0];
  wire [35:0] rd_w1_b4_q = {w1_s1_c[51:44], w1_s2_c[63:36]};

  // Hit evaluation across both ways
  wire w0_gen_ok_c = !way_rd_clash_q[0] && (rd_w0_b2_q[35:25] == gen_q);
  wire w1_gen_ok_c = !way_rd_clash_q[1] && (rd_w1_b2_q[35:25] == gen_q);
  wire w0_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w0_gen_ok_c && (rd_w0_b2_q[24:3] == rd_tag_q);
  wire w1_hit_c    = rd_valid_q && !scrub_busy_q && !flush_i && w1_gen_ok_c && (rd_w1_b2_q[24:3] == rd_tag_q);
  wire any_hit_c   = w0_hit_c || w1_hit_c;

  always_ff @(posedge clk_i) begin : ff_uoc_ctl
    if (rst_i) begin
      gen_q          <= GEN_W'(1);
      scrub_busy_q   <= 1'b1;
      scrub_idx_q    <= '0;
      rd_valid_q     <= 1'b0;
      rd_p2_clash_q  <= 1'b0;
      way_rd_clash_q <= 2'b00;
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
        if (fill_ok_c) begin
          plru_q[wr_idx_c[7:0]] <= !wr_way_c;
          miss_vic_v_q          <= 1'b0;
        end else if (rd_valid_q) begin
          if (any_hit_c) begin
            plru_q[rd_idx_q[7:0]] <= w0_hit_c ? 1'b1 : 1'b0;
          end else begin
            miss_vic_v_q   <= 1'b1;
            miss_vic_idx_q <= rd_idx_q;
            miss_vic_way_q <= !w0_gen_ok_c ? 1'b0 : (!w1_gen_ok_c ? 1'b1 : plru_q[rd_idx_q[7:0]]);
          end
        end
      end

      if (rd_en_i) begin
        rd_idx_q       <= rd_idx_c;
        rd_tag_q       <= rd_tag_c;
        rd_valid_q     <= !scrub_busy_q && !flush_i &&
                          !(fill_ok_c && (wr_idx_c == rd_idx_c)) &&
                          !(patch_ok_c && (aux_patch_idx_i[IDX_W-1:0] == rd_idx_c));
        rd_p2_clash_q  <= pair_ok_c && (pair_idx_c == rd_idx_c);
        way_rd_clash_q <= w_any_wr_clash_c;
      end else if (flush_i || scrub_busy_q) begin
        rd_valid_q     <= 1'b0;
        rd_p2_clash_q  <= 1'b0;
        way_rd_clash_q <= 2'b00;
      end
    end
  end

  logic [35:0] sel_b0_c, sel_b1_c, sel_b3_c, sel_b4_c;
  logic [2:0]  sel_fl_c;
  logic [31:0] aux32_w, p2_aux32_w;
  logic        sext64_w, p2_sext64_w;

  assign sel_b0_c       = w1_hit_c ? rd_w1_b0_q      : rd_w0_b0_q;
  assign sel_b1_c       = w1_hit_c ? rd_w1_b1_q      : rd_w0_b1_q;
  assign sel_fl_c       = w1_hit_c ? rd_w1_b2_q[2:0] : rd_w0_b2_q[2:0];
  assign sel_b3_c       = w1_hit_c ? rd_w1_b3_q      : rd_w0_b3_q;
  assign sel_b4_c       = w1_hit_c ? rd_w1_b4_q      : rd_w0_b4_q;

  assign aux32_w        = sel_b1_c[35:4];
  assign sext64_w       = sel_fl_c[1];
  assign rd_ir_o        = sel_b0_c[35:4];
  assign rd_len_o       = sel_b0_c[3:0];
  assign rd_msz_o       = sel_b1_c[3:0];
  assign rd_is_mem_o    = sel_fl_c[2];
  assign rd_is_vec128_o = sel_fl_c[0];
  assign rd_aux64_o     = sext64_w ? {{32{aux32_w[31]}}, aux32_w} : {32'd0, aux32_w};
  assign rd_hit_o       = any_hit_c;
  assign rd_hit_idx_o   = 10'(rd_idx_q);
  assign rd_hit_way_o   = w1_hit_c;

  assign p2_aux32_w     = sel_b4_c[35:4];
  assign p2_sext64_w    = sel_b4_c[2];
  assign rd_p2_valid_o  = any_hit_c && !rd_p2_clash_q && sel_b4_c[3];
  assign rd_p2_ir_o     = sel_b3_c[35:4];
  assign rd_p2_len_o    = sel_b3_c[3:0];
  assign rd_p2_aux64_o  = p2_sext64_w ? {{32{p2_aux32_w[31]}}, p2_aux32_w} : {32'd0, p2_aux32_w};
  assign rd_p2_msz0_o   = sel_b4_c[1];
  assign rd_p2_is_mem_o = sel_b4_c[0];
  assign scrub_busy_o   = scrub_busy_q;

endmodule : mcu_bsram_uoc

`default_nettype wire
`endif // MCU_BSRAM_UOC_SV_
