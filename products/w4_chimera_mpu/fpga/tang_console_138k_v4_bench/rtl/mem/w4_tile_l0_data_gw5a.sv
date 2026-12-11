// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_tile_l0_data_gw5a.sv -- Gowin GW5AST-138B Hard `SDPB` BSRAM Backend for
// Unmodified Canonical MosaicRV Banked Tile-L0 (`mosaic_tile_l0_bank` with
// `USE_ICS55_HARD_SRAM = 1'b1`).
//
// Why this exists:
//   * Canonical `mosaic_tile_l0_bank` (`SETS=16`, `2 KiB` = 2 banks x 16 x 512b)
//     uses a 64-byte-enable 512-bit behavioral array when `USE_ICS55_HARD_SRAM=0`.
//   * Official GowinSynthesis cannot map a single 512-bit 64-WBE array into
//     32-bit-wide `SDPB` primitives, expanding `2 KiB` into 16,384 FFs + ~18k LUT
//     muxes and pushing GW5AST-138B CLS utilization to 95%.
//   * By binding canonical `mosaic_tile_l0`'s built-in `USE_ICS55_HARD_SRAM=1`
//     interface (`w4_tile_l0_data_ics55`) directly to 16 x `SDPB` (`BIT_WIDTH=32`,
//     4-bit hardware byte-enable on `ADA[3:0]`) per bank (`32` BSRAMs total), we
//     keep `rtl/core/mosaic_tile_l0.sv` and `mosaic_tile_l0_bank.sv` 100%
//     UNMODIFIED while reclaiming ~16,384 FFs and ~18,000 LUTs!
// ============================================================================

`ifndef W4_TILE_L0_DATA_ICS55_SV_
`define W4_TILE_L0_DATA_ICS55_SV_

`default_nettype none

module w4_tile_l0_data_ics55 #(
    parameter int unsigned DEPTH  = 16,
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
    output logic [3:0]        active_slices_o
`ifdef FORMAL
    , output logic [(DEPTH*512)-1:0] f_mem_flat_o
`endif
);

`ifdef GOWIN_EXT_PLL
  // Zero-extend bank line address to 9-bit SDPB word address (DEPTH <= 512)
  logic [8:0] addr9_c;
  generate
    if (ADDR_W >= 9) begin : g_addr_ge9
      assign addr9_c = addr_i[8:0];
    end else begin : g_addr_lt9
      assign addr9_c = {{(9 - ADDR_W){1'b0}}, addr_i};
    end
  endgenerate
`endif

  // Per-128b-slice active tracking (matches canonical power-gating contract)
  logic [3:0] wr_slice_en_c;
  logic [3:0] rd_slice_en_c;
  always_comb begin : comb_slice_act
    for (int unsigned s = 0; s < 4; s = s + 1) begin
      wr_slice_en_c[s] = wr_en_i && (|wbe_i[s * 16 +: 16]);
      rd_slice_en_c[s] = rd_en_i && !wr_en_i && rd_slice_mask_i[s];
    end
  end
  assign active_slices_o = wr_slice_en_c | rd_slice_en_c;

  genvar g;
  generate
    for (g = 0; g < 16; g = g + 1) begin : g_w32
      localparam int unsigned SLICE_ID = g / 4;
      wire [3:0]  wbe4_w = wbe_i[g * 4 +: 4];
      wire        we_w   = wr_en_i && (|wbe4_w);
      wire        re_w   = rd_en_i && !wr_en_i && rd_slice_mask_i[SLICE_ID];
      wire [31:0] di_w   = wdata_i[g * 32 +: 32];
      wire [31:0] do_w;

`ifdef GOWIN_EXT_PLL
      // Direct GW5AST-138B Hard Single-Port SP primitive (512x32b, 1-cyc bypass read,
      // hardware 4-bit byte write-enable on AD[3:0] per GW5A prim_sim.v! Uses 1 BSRAM
      // tile per 32b slice — 32 SP total across both banks, half the BSRAMs of SDPB!)
      SP #(
          .READ_MODE  (1'b0),
          .WRITE_MODE (2'b00),
          .BIT_WIDTH  (32),
          .BLK_SEL    (3'b000),
          .RESET_MODE ("SYNC")
      ) u_sp (
          .DO     (do_w),
          .DI     (di_w),
          .BLKSEL (3'b000),
          .AD     ({addr9_c, 1'b0, wbe4_w}),
          .WRE    (we_w),
          .CLK    (clk_i),
          .CE     (we_w || re_w),
          .OCE    (1'b1),
          .RESET  (1'b0)
      );
`else
      // Cycle-exact 1RW behavioral equivalent for Verilator / Yosys
      (* ram_style = "block" *) logic [31:0] mem_q [0:DEPTH-1];
      logic [31:0] rdat_q;
      always_ff @(posedge clk_i) begin : ff_w32_sram
        if (we_w) begin
          if (wbe4_w[0]) mem_q[addr_i][ 7: 0] <= di_w[ 7: 0];
          if (wbe4_w[1]) mem_q[addr_i][15: 8] <= di_w[15: 8];
          if (wbe4_w[2]) mem_q[addr_i][23:16] <= di_w[23:16];
          if (wbe4_w[3]) mem_q[addr_i][31:24] <= di_w[31:24];
        end
        if (re_w) begin
          rdat_q <= mem_q[addr_i];
        end
      end
      assign do_w = rdat_q;
`endif

      assign rdata_o[g * 32 +: 32] = do_w;
    end
  endgenerate

`ifdef FORMAL
  assign f_mem_flat_o = '0;
`endif

endmodule : w4_tile_l0_data_ics55

`default_nettype wire
`endif // W4_TILE_L0_DATA_ICS55_SV_
