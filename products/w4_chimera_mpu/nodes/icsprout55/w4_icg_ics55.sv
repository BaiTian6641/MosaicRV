// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_icg_ics55.sv -- ICsprout55 v2 (55nm 9T SVT) Integrated Clock Gate Wrapper
//
// Under `ifdef USE_ICS55_ICG_CELL (or USE_HARD_ICG=1), maps onto the official
// 9-track SVT posedge latch-based ICG `CKGTX1_9TSVT` (pins CK/E/TE/Q).
// Otherwise elaborates a clean, latch-free behavioral clock gate for generic
// RTL simulation and lint.
// ============================================================================

`ifndef W4_ICG_ICS55_SV_
`define W4_ICG_ICS55_SV_

`default_nettype none

module w4_icg_ics55 #(
    parameter bit USE_HARD_ICG = 1'b0
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

`ifdef USE_ICS55_ICG_CELL
  if (1'b1) begin : g_hard_icg
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_rst_n;
      assign unused_rst_n = rst_ni;
      /* verilator lint_on UNUSEDSIGNAL */

      CKGTX1_9TSVT u_icg (
          .CK (clk_i),
          .E  (en_i),
          .TE (test_en_i),
          .Q  (gclk_o)
      );
  end
`else
  if (USE_HARD_ICG || 1'b1) begin : g_behav_icg
      logic en_q;
      always_ff @(negedge clk_i or negedge rst_ni) begin : ff_icg_en
        if (!rst_ni) begin
          en_q <= 1'b1;
        end else begin
          en_q <= en_i || test_en_i;
        end
      end

      assign gclk_o = clk_i && en_q;
  end
`endif

endmodule : w4_icg_ics55

`default_nettype wire
`endif // W4_ICG_ICS55_SV_
