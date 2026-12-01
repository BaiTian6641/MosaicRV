// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_icg_ihp_cmos5l.sv -- IHP 130nm 5-Metal Pure CMOS (`ihp-sg13cmos5l`)
// Integrated Clock Gate (ICG) Wrapper.
//
// UW-Madison ECE 551/552 Teaching Notes:
//   * Never gate a clock with a bare `clk_i & en_i` combinational AND gate:
//     any transition on `en_i` while `clk_i == 1'b1` creates a runt pulse
//     (glitch) that violates downstream flip-flop min-pulse-width and hold.
//   * Under `ifdef USE_IHP_CMOS5L_ICG_CELL, this wrapper instantiates the
//     official `sg13cmos5l_stdcell` clock-gating cell `sg13cmos5l_lgcp_1`
//     (pins: `CLK` input, `GATE` input, `GCLK` output; area 27.216 um^2 in
//     `sg13cmos5l_stdcell_typ_1p20V_25C.lib`), which integrates an internal
//     active-low transparent latch + AND gate and is marked `dont_use` for
//     arbitrary combinational synthesis.
//   * The behavioral fallback captures `en_i || test_en_i` on `negedge clk_i`
//     (glitch-free and `$dlatch`-free under Yosys/Verilator). `test_en_i`
//     forces the clock open during scan-shift DFT.
//
// Strictly R01-compliant, zero $mod/$div/$dlatch, Verilator -Wall &
// slang-tidy clean.
// ============================================================================

`ifndef W4_ICG_IHP_CMOS5L_SV_
`define W4_ICG_IHP_CMOS5L_SV_

`default_nettype none

module w4_icg_ihp_cmos5l (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

`ifdef USE_IHP_CMOS5L_ICG_CELL
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rst_n;
  assign unused_rst_n = rst_ni;
  /* verilator lint_on UNUSEDSIGNAL */

  sg13cmos5l_lgcp_1 u_icg (
      .CLK  (clk_i),
      .GATE (en_i | test_en_i),
      .GCLK (gclk_o)
  );
`else
  logic en_q;
  always_ff @(negedge clk_i or negedge rst_ni) begin : ff_icg_en_cmos5l
    if (!rst_ni) begin
      en_q <= 1'b1;
    end else begin
      en_q <= en_i || test_en_i;
    end
  end

  assign gclk_o = clk_i && en_q;
`endif

endmodule : w4_icg_ihp_cmos5l

`default_nettype wire
`endif // W4_ICG_IHP_CMOS5L_SV_
