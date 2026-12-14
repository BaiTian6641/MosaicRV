// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal_ics55_sram_512x64.sv -- Formal Unconstrained Power-On Model for
// `ics55_ecos_sram_512x64_m4` (NO initial block, NO reset -> arbitrary X/poison!)
// ============================================================================
`default_nettype none

module ics55_ecos_sram_512x64_m4 (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [63:0] WEB,
    input  logic [8:0]  A,
    input  logic [63:0] D,
    output logic [63:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  // Deliberately NO initial block and NO reset: Yosys/SMT2 leaves EVERY word
  // in `mem[0:511]` and `Q` as completely unconstrained arbitrary power-on
  // symbolic bit-vectors (mathematical proof of power-on X/poison immunity!).
  logic [63:0] mem [0:511];

  always_ff @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        Q <= mem[A];
      end
    end
  end
endmodule
`default_nettype wire
