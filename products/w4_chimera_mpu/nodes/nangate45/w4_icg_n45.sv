// ============================================================================
// w4_icg_n45.sv -- Nangate45 (45nm) Integrated Clock Gate (ICG) Wrapper.
// Maps to `CLKGATETST_X1` under `ifdef USE_NANGATE45_ICG_CELL with a
// glitch-free, latch-free behavioral fallback for RTL lint/sim/synthesis.
// ============================================================================

`ifndef W4_ICG_N45_SV_
`define W4_ICG_N45_SV_

`default_nettype none

module w4_icg_n45 (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

`ifdef USE_NANGATE45_ICG_CELL
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rst_n;
  assign unused_rst_n = rst_ni;
  /* verilator lint_on UNUSEDSIGNAL */

  CLKGATETST_X1 u_icg (
      .CK   (clk_i),
      .E    (en_i),
      .SE   (test_en_i),
      .GCK  (gclk_o)
  );
`else
  logic en_q;
  always_ff @(negedge clk_i or negedge rst_ni) begin : ff_icg_en
    if (!rst_ni) begin
      en_q <= 1'b1;
    end else begin
      en_q <= en_i || test_en_i;
    end
  end

  assign gclk_o = clk_i && en_q;
`endif

endmodule : w4_icg_n45

`default_nettype wire
`endif // W4_ICG_N45_SV_
