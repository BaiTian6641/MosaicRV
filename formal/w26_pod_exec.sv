// SPDX-License-Identifier: Apache-2.0
// IQ contract: at most two accepted lanes per physical cluster; a donated
// MulDiv is an accepted grant on cluster 0 lane 0. No timing constraint on
// when donations, backpressure, no-grant bubbles or wrap occur.
module w26_pod_exec #(parameter integer K=2)(input wire clk);
  (* anyseq *) reg rst, route_md;
  (* anyseq *) reg [2*K-1:0] fire;
  reg [4*K-1:0] totals;
  wire donation = route_md && fire[0];
  wire [3:0] grants, local_inc;
  mosaic_pod_exec #(.CLUSTERS(K)) dut(.clk(clk), .rst(rst),
    .totals_i(totals), .donate_i(donation), .grants_o(grants), .local_o(local_inc));
  reg past_valid=0;
  reg [3:0] expected_grants, expected_local;
  reg donated;
  wire [3:0] observed =
`ifdef OLD_PMU
     grants - donation;
`else
     local_inc;
`endif
  always @(posedge clk) begin
    if (!past_valid) assume(rst);
    past_valid<=1;
    for (integer i=0;i<K;i=i+1)
      totals[i*4+:4] <= rst ? 0 : totals[i*4+:4]+fire[2*i]+fire[2*i+1];
    expected_grants <= rst ? 0 : $countones(fire);
    expected_local <= rst ? 0 : $countones(fire & ~( (2*K)'(donation) ));
    donated <= !rst && donation;
    if (past_valid) begin
      assert(grants==expected_grants);
      assert(observed==expected_local);
      assert(observed<=2*K && observed+donated==grants);
      cover(!rst && donation && grants==0);
      cover(!rst && donated && !donation && grants==1 && !observed);
      cover(!rst && donated && totals[3:0]==0 && $past(totals[3:0])==15);
    end
  end
endmodule
