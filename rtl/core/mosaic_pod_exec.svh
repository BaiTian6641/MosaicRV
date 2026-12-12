// SPDX-License-Identifier: Apache-2.0
`ifndef MOSAIC_POD_EXEC_SVH_
`define MOSAIC_POD_EXEC_SVH_
// Each cluster grants <= 2 ops per edge. Subtract only a donation from
// the same grant epoch, even across a branch redirect or low-nibble wrap.
module mosaic_pod_exec #(
    parameter integer CLUSTERS = 2
) (
    input  wire                  clk, rst,
    input  wire [4*CLUSTERS-1:0] totals_i,
    input  wire                  donate_i,
    output logic [3:0]           grants_o,
    output wire [3:0]            local_o
);
  logic [4*CLUSTERS-1:0] prev_q;
  logic donated_q;
  always_ff @(posedge clk) begin
    prev_q    <= rst ? '0 : totals_i;
    donated_q <= !rst && donate_i;
  end
  always_comb begin
    grants_o = '0;
    for (integer k = 0; k < CLUSTERS; k = k+1)
      grants_o = grants_o + (totals_i[4*k +: 4] - prev_q[4*k +: 4]);
  end
  assign local_o = (donated_q && |grants_o) ? grants_o - 1'b1 : grants_o;
`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (!rst && donated_q) assert (grants_o != 0);
  end
`endif
endmodule
`endif
