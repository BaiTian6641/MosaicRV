// SPDX-License-Identifier: Apache-2.0
// tech_icg.sv - Clock Gating Cell Wrapper for HyperPIO-TT
//
// Defaults to flat single-clock bypass (`assign gclk_o = clk_i`) for Tiny Tapeout
// IHP SG13CMOS5L OpenROAD CTS robustness and zero latch-gate STA ambiguity.
// Define `ENABLE_LATCH_ICG` for behavioral latch gating in power analysis.

module tech_icg (
  input  logic clk_i,
  input  logic en_i,
  input  logic test_en_i,
  output logic gclk_o
);

`ifdef ENABLE_LATCH_ICG
  (* keep = "true" *) logic en_lat_q;
  always_latch begin
    if (!clk_i) begin
      en_lat_q = en_i | test_en_i;
    end
  end
  assign gclk_o = clk_i & en_lat_q;
`else
  assign gclk_o = clk_i;
  wire _unused_icg = &{1'b0, en_i, test_en_i};
`endif

endmodule : tech_icg
