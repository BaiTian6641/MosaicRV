// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_l1d_data_ics55.sv -- W4_STD_PROD 64 KiB 2-Bank L1D Hard-SRAM Array Wrapper
//                         for ICsprout55 v2 (55nm 9T)
//
// Geometry: 2 independent banks x 4 ways x 8 word sub-arrays x 128 sets x 64b
//           = 64 KiB total, preserving full concurrent bank + word sub-array
//           read/write/byte-mask semantics of `mosaic_cache_bank`.
//   - Data macros: 64x `ics55_ecos_sram_128x64_m4_vt2` (32 per bank)
//                  bare macro area ~0.8135 mm^2
//   - Optional tag macros (`TAG_SRAM_EN=1`):
//                  16x `ics55_ecos_sram_128x32_m4_ww` (8 per bank, 2x32b/tag)
//                  bare macro area ~0.1119 mm^2
// ============================================================================

`ifndef W4_L1D_DATA_ICS55_SV_
`define W4_L1D_DATA_ICS55_SV_

`default_nettype none

module w4_l1d_data_ics55 #(
    parameter int unsigned BANKS          = 2,
    parameter int unsigned BANK_SETS      = 128,
    parameter int unsigned WAYS           = 4,
    parameter int unsigned WORDS_PER_LINE = 8,
    parameter int unsigned WORD_W         = 64,
    parameter int unsigned TAG_W          = 50,
    parameter bit          USE_HARD_SRAM  = 1'b1,
    parameter bit          TAG_SRAM_EN    = 1'b1,
    localparam int unsigned SET_W         = (BANK_SETS <= 1) ? 1 : $clog2(BANK_SETS),
    localparam int unsigned WORD_BYTES    = WORD_W / 8,
    localparam int unsigned LINE_BITS     = WORDS_PER_LINE * WORD_W
) (
    input  logic                                            clk_i,
    input  logic [BANKS-1:0][WAYS-1:0][WORDS_PER_LINE-1:0]  word_ce_i,
    input  logic [BANKS-1:0][WAYS-1:0][WORDS_PER_LINE-1:0]  word_we_i,
    input  logic [BANKS-1:0][WORD_BYTES-1:0]                word_wmask_i,
    input  logic [BANKS-1:0][SET_W-1:0]                     bank_set_i,
    input  logic [BANKS-1:0][LINE_BITS-1:0]                 bank_wdata_i,
    output logic [BANKS-1:0][WAYS-1:0][LINE_BITS-1:0]       bank_rdata_o,

    input  logic [BANKS-1:0][WAYS-1:0]                      tag_ce_i,
    input  logic [BANKS-1:0][WAYS-1:0]                      tag_we_i,
    input  logic [BANKS-1:0][TAG_W-1:0]                     tag_wdata_i,
    output logic [BANKS-1:0][WAYS-1:0][TAG_W-1:0]           tag_rdata_o
);

  if ((BANK_SETS != 128) || (WORD_W != 64) || (TAG_W > 64)) begin : g_bad_geom
      w4_l1d_data_ics55_unsupported_geometry u_bad_geom ();
    end

    for (genvar b = 0; b < BANKS; b = b + 1) begin : g_bank
      for (genvar w = 0; w < WAYS; w = w + 1) begin : g_way
        for (genvar wd = 0; wd < WORDS_PER_LINE; wd = wd + 1) begin : g_word
          w4_sram_1rw_ics55 #(
              .DEPTH         (128),
              .DATA_W        (64),
              .USE_HARD_SRAM (USE_HARD_SRAM)
          ) u_word_128x64 (
              .clk_i   (clk_i),
              .ce_i    (word_ce_i[b][w][wd]),
              .we_i    (word_we_i[b][w][wd]),
              .wmask_i (word_wmask_i[b]),
              .addr_i  (bank_set_i[b]),
              .wdata_i (bank_wdata_i[b][wd * WORD_W +: WORD_W]),
              .rdata_o (bank_rdata_o[b][w][wd * WORD_W +: WORD_W])
          );
        end

        if (TAG_SRAM_EN) begin : g_tag_sram
          logic [63:0] tag_wdata_pad_c;
          logic [63:0] tag_rdata_pad_w;
          assign tag_wdata_pad_c = {{(64 - TAG_W){1'b0}}, tag_wdata_i[b]};

          w4_sram_1rw_ics55 #(
              .DEPTH         (128),
              .DATA_W        (32),
              .USE_HARD_SRAM (USE_HARD_SRAM)
          ) u_tag_lo_128x32 (
              .clk_i   (clk_i),
              .ce_i    (tag_ce_i[b][w]),
              .we_i    (tag_we_i[b][w]),
              .wmask_i (4'hF),
              .addr_i  (bank_set_i[b]),
              .wdata_i (tag_wdata_pad_c[31:0]),
              .rdata_o (tag_rdata_pad_w[31:0])
          );

          w4_sram_1rw_ics55 #(
              .DEPTH         (128),
              .DATA_W        (32),
              .USE_HARD_SRAM (USE_HARD_SRAM)
          ) u_tag_hi_128x32 (
              .clk_i   (clk_i),
              .ce_i    (tag_ce_i[b][w]),
              .we_i    (tag_we_i[b][w]),
              .wmask_i (4'hF),
              .addr_i  (bank_set_i[b]),
              .wdata_i (tag_wdata_pad_c[63:32]),
              .rdata_o (tag_rdata_pad_w[63:32])
          );

          assign tag_rdata_o[b][w] = tag_rdata_pad_w[TAG_W-1:0];
          /* verilator lint_off UNUSEDSIGNAL */
          logic [63-TAG_W:0] unused_tag_hi;
          assign unused_tag_hi = tag_rdata_pad_w[63:TAG_W];
          /* verilator lint_on UNUSEDSIGNAL */
        end else begin : g_tag_behav
          (* ram_style = "block" *) logic [TAG_W-1:0] tag_mem_q [0:BANK_SETS-1];
          logic [TAG_W-1:0] tag_rdata_q;
          always_ff @(posedge clk_i) begin : ff_tag
            if (tag_ce_i[b][w]) begin
              if (tag_we_i[b][w]) begin
                tag_mem_q[bank_set_i[b]] <= tag_wdata_i[b];
              end else begin
                tag_rdata_q <= tag_mem_q[bank_set_i[b]];
              end
            end
          end
          assign tag_rdata_o[b][w] = tag_rdata_q;
        end
      end
    end

endmodule : w4_l1d_data_ics55

`default_nettype wire
`endif // W4_L1D_DATA_ICS55_SV_
