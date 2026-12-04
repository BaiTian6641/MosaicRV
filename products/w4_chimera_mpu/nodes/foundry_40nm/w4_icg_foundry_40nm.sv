// ============================================================================
// w4_icg_foundry_40nm.sv -- Generic 40nm Foundry Integrated Clock Gate (ICG)
// Wrapper with DFT scan-enable (`test_en_i`) bypass and latch-free fallback.
// ============================================================================

`ifndef W4_ICG_FOUNDRY_40NM_SV_
`define W4_ICG_FOUNDRY_40NM_SV_

`default_nettype none

module w4_icg_foundry_40nm (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

`ifdef USE_FOUNDRY_40NM_ICG_CELL
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_rst_n;
  assign unused_rst_n = rst_ni;
  /* verilator lint_on UNUSEDSIGNAL */

  foundry_40nm_icg_cell u_icg (
      .CP  (clk_i),
      .E   (en_i),
      .TE  (test_en_i),
      .Q   (gclk_o)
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

endmodule : w4_icg_foundry_40nm

`default_nettype wire
`endif // W4_ICG_FOUNDRY_40NM_SV_
