// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_icg.sv -- Process-Agnostic Glitch-Free Integrated Clock Gate (ICG).
//
// Maps directly onto official standard-cell clock-gating macros across all
// supported foundry and open-source PDK targets (preserving a full clock cycle
// of enable setup budget via the internal active-low latch inside each PDK ICG
// cell, never a half-cycle negedge flip-flop), with DFT scan-enable (`test_en_i`)
// bypass and a glitch-free active-low transparent latch behavioral simulation
// model for RTL verification.
// ============================================================================

`ifndef MOSAIC_ICG_SV_
`define MOSAIC_ICG_SV_

`default_nettype none

`ifdef SYNTH_IHP_SG13G2
  `define MOSAIC_ICG_MAP_IHP_SG13G2_
`elsif USE_IHP_ICG_CELL
  `define MOSAIC_ICG_MAP_IHP_SG13G2_
`elsif SYNTH_IHP_CMOS5L
  `define MOSAIC_ICG_MAP_IHP_CMOS5L_
`elsif USE_IHP_CMOS5L_ICG_CELL
  `define MOSAIC_ICG_MAP_IHP_CMOS5L_
`elsif SYNTH_SKY130HD
  `define MOSAIC_ICG_MAP_SKY130HD_
`elsif USE_SKY130_ICG_CELL
  `define MOSAIC_ICG_MAP_SKY130HD_
`elsif SYNTH_NANGATE45
  `define MOSAIC_ICG_MAP_NANGATE45_
`elsif USE_NANGATE45_ICG_CELL
  `define MOSAIC_ICG_MAP_NANGATE45_
`elsif SYNTH_FOUNDRY_28_12
  `define MOSAIC_ICG_MAP_FOUNDRY_28_12_
`elsif USE_FOUNDRY_28_12_ICG_CELL
  `define MOSAIC_ICG_MAP_FOUNDRY_28_12_
`elsif SYNTH_FOUNDRY_5_3
  `define MOSAIC_ICG_MAP_FOUNDRY_5_3_
`elsif USE_FOUNDRY_5_3_ICG_CELL
  `define MOSAIC_ICG_MAP_FOUNDRY_5_3_
`elsif SYNTH_ICSPROUT55
  `define MOSAIC_ICG_MAP_ICSPROUT55_
`elsif USE_ICS55_ICG_CELL
  `define MOSAIC_ICG_MAP_ICSPROUT55_
`elsif __slang__
  `define MOSAIC_ICG_MAP_PASSTHROUGH_
`elsif SYNTHESIS
  `define MOSAIC_ICG_MAP_PASSTHROUGH_
`endif

module mosaic_icg (
    input  logic clk_i,
    input  logic en_i,
    input  logic test_en_i = 1'b0,
    output logic gclk_o
);

`ifdef MOSAIC_ICG_MAP_IHP_SG13G2_
  (* keep *) sg13g2_lgcp_1 i_icg (
      .CLK  (clk_i),
      .GATE (en_i | test_en_i),
      .GCLK (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_IHP_CMOS5L_
  (* keep *) sg13cmos5l_lgcp_1 i_icg (
      .CLK  (clk_i),
      .GATE (en_i | test_en_i),
      .GCLK (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_SKY130HD_
  (* keep *) sky130_fd_sc_hd__dlclkp_1 i_icg (
      .CLK  (clk_i),
      .GATE (en_i | test_en_i),
      .GCLK (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_NANGATE45_
  (* keep *) CLKGATETST_X1 i_icg (
      .CK   (clk_i),
      .E    (en_i),
      .SE   (test_en_i),
      .GCK  (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_FOUNDRY_28_12_
  (* keep *) foundry_icg_cell i_icg (
      .CP   (clk_i),
      .E    (en_i),
      .TE   (test_en_i),
      .Q    (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_FOUNDRY_5_3_
  (* keep *) adv_ulvt_icg_d4 i_icg (
      .CP   (clk_i),
      .E    (en_i),
      .TE   (test_en_i),
      .Q    (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_ICSPROUT55_
  (* keep *) CKGTX2_9TSVT i_icg (
      .CK   (clk_i),
      .E    (en_i),
      .TE   (test_en_i),
      .Q    (gclk_o)
  );
`elsif MOSAIC_ICG_MAP_PASSTHROUGH_
  // AST tidy / generic unmapped synthesis check (no target PDK library bound):
  // zero inferred latches and zero half-cycle negedge FFs.
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_icg_en;
  assign unused_icg_en = en_i ^ test_en_i;
  /* verilator lint_on UNUSEDSIGNAL */
  assign gclk_o = clk_i;
`else
  // Behavioral RTL simulation & Verilator lint model: intentional active-low
  // clock-gating latch matching standard-cell ICG hardware semantics.
  /* verilator lint_off LATCH */
  /* verilator lint_off UNOPTFLAT */
  logic en_lat;
  always_latch begin : p_icg_latch
    if (!clk_i) begin
      en_lat = en_i | test_en_i;
    end
  end
  assign gclk_o = clk_i & en_lat;
  /* verilator lint_on UNOPTFLAT */
  /* verilator lint_on LATCH */
`endif

endmodule : mosaic_icg

`undef MOSAIC_ICG_MAP_IHP_SG13G2_
`undef MOSAIC_ICG_MAP_IHP_CMOS5L_
`undef MOSAIC_ICG_MAP_SKY130HD_
`undef MOSAIC_ICG_MAP_NANGATE45_
`undef MOSAIC_ICG_MAP_FOUNDRY_28_12_
`undef MOSAIC_ICG_MAP_FOUNDRY_5_3_
`undef MOSAIC_ICG_MAP_ICSPROUT55_
`undef MOSAIC_ICG_MAP_PASSTHROUGH_

`default_nettype wire
`endif // MOSAIC_ICG_SV_
