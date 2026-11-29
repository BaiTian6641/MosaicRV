// ============================================================================
// w4_icg_sky130.sv -- SkyWater 130nm HD Integrated Clock Gate (ICG) Wrapper.
// Maps to `sky130_fd_sc_hd__dlclkp_1` under `ifdef USE_SKY130_ICG_CELL,
// with a glitch-free, latch-free behavioral fallback for RTL sim/lint/Yosys.
// ============================================================================

`ifndef W4_ICG_SKY130_SV_
`define W4_ICG_SKY130_SV_

`default_nettype none

module w4_icg_sky130 (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

`ifdef USE_SKY130_ICG_CELL
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rst_n;
  assign unused_rst_n = rst_ni;
  /* verilator lint_on UNUSEDSIGNAL */

  sky130_fd_sc_hd__dlclkp_1 u_icg (
      .CLK  (clk_i),
      .GATE (en_i | test_en_i),
      .GCLK (gclk_o)
  );
`else
  // Glitch-free negedge-sampled enable gate (passes Verilator, slang-tidy & Yosys 0-latch)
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

endmodule : w4_icg_sky130

`default_nettype wire
`endif // W4_ICG_SKY130_SV_
