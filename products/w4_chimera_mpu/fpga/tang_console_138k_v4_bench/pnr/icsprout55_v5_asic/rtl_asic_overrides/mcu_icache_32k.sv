// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_icache_32k.sv (ICsprout55 55nm Hard-SRAM Override)
//
// 100% port- and cycle-equivalent hard-SRAM binding for 32 KiB L1 I-Cache:
//   * Data Array (4096 x 64b = 32 KiB): 8 x `ics55_ecos_sram_512x64_m4`
//     (selected by `widx[11:9]`; only 1/8 data macros wakes per access!)
//   * Tag Array  (1024 x 17b = 2.125 KiB): 1 x `ics55_ecos_sram_512x64_m4`
//     (2 x 17b tags packed per 64b row indexed by `lidx[9:1]`, bit-masked
//      via `WEB` on `lidx[0]` -> 9 total `512x64_m4` macros!)
//   * Valid Vector: 1024-bit FF vector for 1-cycle synchronous reset & FENCE.I.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_ICACHE_32K_SV_
`define MCU_ICACHE_32K_SV_

`default_nettype none

module mcu_icache_32k (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_i,

    // Synchronous 1-Cycle Lookup Port (word address = pc[31:3])
    input  logic        rd_en_i,
    input  logic [28:0] rd_adr_i,
    output logic        rd_hit_o,
    output logic [63:0] rd_dat_o,

    // Refill Write Port (4 sequential 64-bit beats per 32-byte line)
    input  logic        wr_en_i,
    input  logic [28:0] wr_adr_i,
    input  logic [63:0] wr_dat_i,
    input  logic        wr_commit_line_i,

    // 64-bit Hardware PMU
    input  logic        pmu_hit_inc_i,
    input  logic        pmu_miss_inc_i,
    output logic [63:0] pmu_hits_o,
    output logic [63:0] pmu_misses_o,

    // [A0-P1-01]: Zero-overhead MBIST collar across 9x 512x64b ECOS SRAMs (0..7=data, 8=tag)
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [3:0]  mbist_sel_i  = 4'd0,
    input  logic [8:0]  mbist_addr_i = 9'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_dout_o
);
  wire [9:0]  rd_lidx_c = rd_adr_i[11:2] ^ {3'b000, rd_adr_i[18:12]};
  wire [11:0] rd_widx_c = {rd_lidx_c, rd_adr_i[1:0]};
  wire [16:0] rd_tag_c  = rd_adr_i[28:12];

  wire [9:0]  wr_lidx_c = wr_adr_i[11:2] ^ {3'b000, wr_adr_i[18:12]};
  wire [11:0] wr_widx_c = {wr_lidx_c, wr_adr_i[1:0]};
  wire [16:0] wr_tag_c  = wr_adr_i[28:12];

  wire [2:0]  rd_dbank_c = rd_widx_c[11:9];
  wire [2:0]  wr_dbank_c = wr_widx_c[11:9];

  // 8 x 512x64b Hard-SRAM Data Banks (32 KiB)
  logic [63:0] dat_bank_q [0:7];
  logic [63:0] dat_mbist_q [0:7];
  genvar gb;
  generate
    for (gb = 0; gb < 8; gb = gb + 1) begin : g_ic_dat
      wire b_we_c = wr_en_i && (wr_dbank_c == gb[2:0]);
      wire b_re_c = rd_en_i && !wr_en_i && (rd_dbank_c == gb[2:0]);
      ics55_sram_1rw_512x64_hold u_dat_sram (
          .clk_i        (clk_i),
          .rst_i        (rst_i),
          .we_i         (b_we_c),
          .wbit_en_i    (64'hFFFF_FFFF_FFFF_FFFF),
          .waddr_i      (wr_widx_c[8:0]),
          .wdata_i      (wr_dat_i),
          .re_i         (b_re_c),
          .raddr_i      (rd_widx_c[8:0]),
          .rdata_o      (dat_bank_q[gb]),
          .mbist_en_i   (mbist_en_i && (mbist_sel_i == gb[3:0])),
          .mbist_we_i   (mbist_we_i),
          .mbist_addr_i (mbist_addr_i),
          .mbist_din_i  (mbist_din_i),
          .mbist_q_o    (dat_mbist_q[gb])
      );
    end
  endgenerate

  // 1 x 512x64b Packed Tag Hard-SRAM (2 x 17b tags per row, bit-masked on lidx[0])
  wire        tag_we_c    = wr_en_i && wr_commit_line_i;
  wire [63:0] tag_wmask_c = wr_lidx_c[0] ? 64'h0001_FFFF_0000_0000 : 64'h0000_0000_0001_FFFF;
  wire [63:0] tag_wdat_c  = {15'd0, wr_tag_c, 15'd0, wr_tag_c};
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] tag_row_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] tag_mbist_q_w;
  logic [3:0]  mbist_sel_q;

  ics55_sram_1rw_512x64_hold u_tag_sram (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (tag_we_c),
      .wbit_en_i    (tag_wmask_c),
      .waddr_i      (wr_lidx_c[9:1]),
      .wdata_i      (tag_wdat_c),
      .re_i         (rd_en_i && !tag_we_c),
      .raddr_i      (rd_lidx_c[9:1]),
      .rdata_o      (tag_row_w),
      .mbist_en_i   (mbist_en_i && (mbist_sel_i == 4'd8)),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i),
      .mbist_q_o    (tag_mbist_q_w)
  );
  always_ff @(posedge clk_i) begin : ff_ic_mbist_sel
    if (rst_i) mbist_sel_q <= 4'd0;
    else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
  end
  assign mbist_dout_o = (mbist_sel_q == 4'd8) ? tag_mbist_q_w : dat_mbist_q[mbist_sel_q[2:0]];

  logic [2:0]    rd_dbank_q;
  logic [9:0]    rd_lidx_q;
  logic [16:0]   rd_tag_req_q;
  logic          rd_clash_q;
  logic [1023:0] valid_q;
  logic [63:0]   pmu_hits_q;
  logic [63:0]   pmu_misses_q;

  always_ff @(posedge clk_i) begin : ff_ic_ctrl
    if (rst_i) begin
      valid_q      <= 1024'd0;
      rd_dbank_q   <= 3'd0;
      rd_lidx_q    <= 10'd0;
      rd_tag_req_q <= 17'd0;
      rd_clash_q   <= 1'b0;
      pmu_hits_q   <= 64'd0;
      pmu_misses_q <= 64'd0;
    end else begin
      if (flush_i) begin
        valid_q <= 1024'd0;
      end else if (wr_en_i) begin
        valid_q[wr_lidx_c] <= wr_commit_line_i;
      end

      if (rd_en_i) begin
        rd_dbank_q   <= rd_dbank_c;
        rd_lidx_q    <= rd_lidx_c;
        rd_tag_req_q <= rd_tag_c;
        // Safe miss if a simultaneous write ever occurred in standalone tests
        rd_clash_q   <= wr_en_i;
      end

      if (pmu_hit_inc_i)  pmu_hits_q   <= pmu_hits_q   + 64'd1;
      if (pmu_miss_inc_i) pmu_misses_q <= pmu_misses_q + 64'd1;
    end
  end

  wire [16:0] rd_tag_mem_c = rd_lidx_q[0] ? tag_row_w[48:32] : tag_row_w[16:0];

  assign rd_hit_o     = !rd_clash_q && valid_q[rd_lidx_q] && (rd_tag_mem_c == rd_tag_req_q);
  assign rd_dat_o     = dat_bank_q[rd_dbank_q];
  assign pmu_hits_o   = pmu_hits_q;
  assign pmu_misses_o = pmu_misses_q;

endmodule : mcu_icache_32k

`default_nettype wire
`endif // MCU_ICACHE_32K_SV_
