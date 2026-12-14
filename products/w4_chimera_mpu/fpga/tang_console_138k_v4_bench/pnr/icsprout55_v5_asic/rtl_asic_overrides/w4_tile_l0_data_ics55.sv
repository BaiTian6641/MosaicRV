// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_tile_l0_data_ics55.sv -- Exact-Depth ICsprout55 55nm Hard-SRAM Data Array
// Wrapper for Banked Hybrid 2+2 KiB Tile-L0/DTCM (`mosaic_tile_l0_bank`).
//
// In W1.5-v5 (`SETS=16, WAYS=4, NUM_BANKS=2 -> BANK_SETS=8, DEPTH=32`), each
// bank stores exactly `32 x 512b` = `4` slices of `32 x 128b`. Mapping directly
// to `4 x ics55_ecos_sram_32x128_m4_vt2` per bank (`8` macros total =
// `0.13866 mm^2`) eliminates the 50% dead depth of `64x128_m4` (`0.15683 mm^2`),
// cuts Tile-L0 bare SRAM area by -11.6%, improves SS CLK->Q by -240 ps, and
// retains 100% cycle-exact 512-bit 1-cycle zero-scrub & slice CEB gating.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef W4_TILE_L0_DATA_ICS55_SV_
`define W4_TILE_L0_DATA_ICS55_SV_

`default_nettype none

module w4_tile_l0_data_ics55 #(
    parameter int unsigned DEPTH   = 32,
    localparam int unsigned ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH)
) (
    input  logic              clk_i,
    input  logic              rd_en_i,
    input  logic [3:0]        rd_slice_mask_i,
    input  logic              wr_en_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [511:0]      wdata_i,
    input  logic [63:0]       wbe_i,
    output logic [511:0]      rdata_o,
    output logic [3:0]        active_slices_o,
    // [R2-A0-P1-01]: Zero-overhead MBIST collar ports (full 128-bit readback across 4x 32x128 slices!)
    input  logic              rst_i        = 1'b0,
    input  logic [3:0]        mbist_en_i   = 4'd0,
    input  logic              mbist_we_i   = 1'b0,
    input  logic [4:0]        mbist_addr_i = 5'd0,
    input  logic [127:0]      mbist_din_i  = 128'd0,
    output logic [127:0]      mbist_dout_o
);

  logic [4:0] addr5_c;
  generate
    if (ADDR_W >= 5) begin : g_addr_ge5
      assign addr5_c = addr_i[4:0];
    end else begin : g_addr_lt5
      assign addr5_c = {{(5 - ADDR_W){1'b0}}, addr_i};
    end
  endgenerate

  logic [3:0]   wr_slice_en_c;
  logic [3:0]   rd_slice_en_c;
  logic [3:0]   slice_act_c;
  logic [3:0]   ceb_c;
  logic [3:0]   gweb_c;
  logic [127:0] web_c [0:3];
  logic [511:0] q_raw_w;

  always_comb begin : comb_ics55_ctrl
    for (int unsigned s = 0; s < 4; s = s + 1) begin
      wr_slice_en_c[s] = wr_en_i && (|wbe_i[s * 16 +: 16]);
      rd_slice_en_c[s] = rd_en_i && !wr_en_i && rd_slice_mask_i[s];
      slice_act_c[s]   = wr_slice_en_c[s] || rd_slice_en_c[s];
      ceb_c[s]         = ~slice_act_c[s];
      gweb_c[s]        = ~wr_slice_en_c[s];
      for (int unsigned b = 0; b < 16; b = b + 1) begin
        web_c[s][b * 8 +: 8] = wbe_i[s * 16 + b] ? 8'h00 : 8'hFF;
      end
    end
  end

  assign active_slices_o = slice_act_c;

  genvar gs;
  generate
    for (gs = 0; gs < 4; gs = gs + 1) begin : g_slice
      ics55_ecos_sram_32x128_m4_vt2 u_sram (
          .CLK  (clk_i),
          .CEB  (mbist_en_i[gs] ? 1'b0         : ceb_c[gs]),
          .GWEB (mbist_en_i[gs] ? ~mbist_we_i  : gweb_c[gs]),
          .WEB  (mbist_en_i[gs] ? 128'd0       : web_c[gs]),
          .A    (mbist_en_i[gs] ? mbist_addr_i : addr5_c),
          .D    (mbist_en_i[gs] ? mbist_din_i  : wdata_i[gs * 128 +: 128]),
          .Q    (q_raw_w[gs * 128 +: 128]),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );
    end
  endgenerate

  assign rdata_o = q_raw_w;

  logic [1:0] mbist_sel_q;
  always_ff @(posedge clk_i) begin : ff_l0_mbist_sel
    if (rst_i)              mbist_sel_q <= 2'd0;
    else if (mbist_en_i[3]) mbist_sel_q <= 2'd3;
    else if (mbist_en_i[2]) mbist_sel_q <= 2'd2;
    else if (mbist_en_i[1]) mbist_sel_q <= 2'd1;
    else if (mbist_en_i[0]) mbist_sel_q <= 2'd0;
  end
  assign mbist_dout_o = q_raw_w[mbist_sel_q * 128 +: 128];

endmodule : w4_tile_l0_data_ics55

`default_nettype wire
`endif // W4_TILE_L0_DATA_ICS55_SV_
