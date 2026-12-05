// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_l1i_data_ics55.sv -- W4_STD_PROD 64 KiB L1I Hard-SRAM Array Wrapper
//                         for ICsprout55 v2 (55nm 9T)
//
// Geometry: 4 ways x 256 sets x 512-bit cache lines = 64 KiB
//   - Data macros: 16x `ics55_ecos_sram_256x128_m4` (4 ways x 4x128b slices)
//                  bare macro area ~0.5316 mm^2
//   - Optional tag macros (`TAG_SRAM_EN=1`):
//                  4x `ics55_ecos_sram_256x64_m4_ww` (4 ways x 256 x 50b tag)
//                  bare macro area ~0.0700 mm^2
// ============================================================================

`ifndef W4_L1I_DATA_ICS55_SV_
`define W4_L1I_DATA_ICS55_SV_

`default_nettype none

module w4_l1i_data_ics55 #(
    parameter int unsigned SETS          = 256,
    parameter int unsigned WAYS          = 4,
    parameter int unsigned LINE_BITS     = 512,
    parameter int unsigned TAG_W         = 50,
    parameter bit          USE_HARD_SRAM = 1'b1,
    parameter bit          TAG_SRAM_EN   = 1'b1,
    localparam int unsigned SET_W        = (SETS <= 1) ? 1 : $clog2(SETS),
    localparam int unsigned LINE_BYTES   = LINE_BITS / 8
) (
    input  logic                            clk_i,
    input  logic [WAYS-1:0]                 data_ce_i,
    input  logic [WAYS-1:0]                 data_we_i,
    input  logic [LINE_BYTES-1:0]           data_wmask_i,
    input  logic [SET_W-1:0]                data_set_i,
    input  logic [LINE_BITS-1:0]            data_wdata_i,
    output logic [WAYS-1:0][LINE_BITS-1:0]  data_rdata_o,

    input  logic [WAYS-1:0]                 tag_ce_i,
    input  logic [WAYS-1:0]                 tag_we_i,
    input  logic [SET_W-1:0]                tag_set_i,
    input  logic [TAG_W-1:0]                tag_wdata_i,
    output logic [WAYS-1:0][TAG_W-1:0]      tag_rdata_o
);

  localparam int unsigned SLICE_W     = 128;
  localparam int unsigned SLICES      = LINE_BITS / SLICE_W;
  localparam int unsigned SLICE_BYTES = SLICE_W / 8;

  if ((SETS != 256) || (LINE_BITS != 512) || (TAG_W > 64)) begin : g_bad_geom
      w4_l1i_data_ics55_unsupported_geometry u_bad_geom ();
    end

    for (genvar w = 0; w < WAYS; w = w + 1) begin : g_way
      for (genvar s = 0; s < SLICES; s = s + 1) begin : g_slice
        w4_sram_1rw_ics55 #(
            .DEPTH         (256),
            .DATA_W        (128),
            .USE_HARD_SRAM (USE_HARD_SRAM)
        ) u_data_256x128 (
            .clk_i   (clk_i),
            .ce_i    (data_ce_i[w]),
            .we_i    (data_we_i[w]),
            .wmask_i (data_wmask_i[s * SLICE_BYTES +: SLICE_BYTES]),
            .addr_i  (data_set_i),
            .wdata_i (data_wdata_i[s * SLICE_W +: SLICE_W]),
            .rdata_o (data_rdata_o[w][s * SLICE_W +: SLICE_W])
        );
      end

      if (TAG_SRAM_EN) begin : g_tag_sram
        logic [63:0] tag_wdata_pad_c;
        logic [63:0] tag_rdata_pad_w;
        assign tag_wdata_pad_c = {{(64 - TAG_W){1'b0}}, tag_wdata_i};

        w4_sram_1rw_ics55 #(
            .DEPTH         (256),
            .DATA_W        (64),
            .USE_HARD_SRAM (USE_HARD_SRAM)
        ) u_tag_256x64 (
            .clk_i   (clk_i),
            .ce_i    (tag_ce_i[w]),
            .we_i    (tag_we_i[w]),
            .wmask_i (8'hFF),
            .addr_i  (tag_set_i),
            .wdata_i (tag_wdata_pad_c),
            .rdata_o (tag_rdata_pad_w)
        );

        assign tag_rdata_o[w] = tag_rdata_pad_w[TAG_W-1:0];
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63-TAG_W:0] unused_tag_hi;
        assign unused_tag_hi = tag_rdata_pad_w[63:TAG_W];
        /* verilator lint_on UNUSEDSIGNAL */
      end else begin : g_tag_behav
        (* ram_style = "block" *) logic [TAG_W-1:0] tag_mem_q [0:SETS-1];
        logic [TAG_W-1:0] tag_rdata_q;
        always_ff @(posedge clk_i) begin : ff_tag
          if (tag_ce_i[w]) begin
            if (tag_we_i[w]) begin
              tag_mem_q[tag_set_i] <= tag_wdata_i;
            end else begin
              tag_rdata_q <= tag_mem_q[tag_set_i];
            end
          end
        end
        assign tag_rdata_o[w] = tag_rdata_q;
      end
    end

endmodule : w4_l1i_data_ics55

`default_nettype wire
`endif // W4_L1I_DATA_ICS55_SV_
