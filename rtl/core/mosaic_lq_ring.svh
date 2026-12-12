// SPDX-License-Identifier: Apache-2.0
// Stationary slots. The occupied span can exceed the number of live loads.
// Only the free arc beginning at tail may be reused. Never repack an in-flight
// request, its forwarding snapshot or its physical replay/fault tag.
`ifndef MOSAIC_LQ_RING_SVH_
`define MOSAIC_LQ_RING_SVH_
module mosaic_lq_ring #(
    parameter integer N = 32,
    localparam integer I = (N <= 1) ? 1 : $clog2(N),
    localparam integer C = $clog2(N + 1)
) (
    input  wire [I-1:0] head_i, tail_i,
    input  wire [C-1:0] count_i,
    input  wire [N-1:0] valid_i, keep_i,
    input  wire         flush_i, partial_i, dual_i, pop0_i, pop1_i,
    input  wire         alloc0_i, alloc1_i,
    output wire         ready0_o, ready1_o, push0_o, push1_o,
    output wire [I-1:0] second_o,
    output logic [I-1:0] head_o, tail_o,
    output logic [C-1:0] count_o,
    output logic [N-1:0] valid_o
);
  function automatic [I-1:0] succ(input [I-1:0] p);
    succ = (p == I'(N-1)) ? '0 : p + 1'b1;
  endfunction

  function automatic [I-1:0] encode_first(input [N-1:0] m);
    logic [N-1:0] one;
    begin
      one = m & (~m + 1'b1);
      encode_first = '0;
      for (integer k = 0; k < N; k = k+1)
        encode_first = encode_first | ({I{one[k]}} & I'(k));
    end
  endfunction

  wire [I-1:0] h1 = succ(head_i);
  wire [I-1:0] t1 = succ(tail_i);
  wire empty = count_i == '0;
  assign ready0_o = !flush_i && !partial_i && (empty || head_i != tail_i);
  assign ready1_o = dual_i && ready0_o && (N > 1) && (empty || head_i != t1);
  assign push0_o = alloc0_i && ready0_o;
  assign push1_o = alloc1_i && ready1_o;
  assign second_o = push0_o ? t1 : tail_i;

  wire [N-1:0] kept = valid_i & keep_i;
  wire [N-1:0] hi = {N{1'b1}} << head_i;
  wire [N-1:0] first_mask = |(kept & hi) ? (kept & hi) : kept;
  wire [N-1:0] last_mask = |(kept & ~hi) ? (kept & ~hi) : kept;
  wire [N-1:0] reverse_last;
  for (genvar k = 0; k < N; k = k+1) begin : g_reverse
    assign reverse_last[k] = last_mask[N-1-k];
  end
  wire [I-1:0] last = I'(N-1) - encode_first(reverse_last);

  // Precompute the successor beyond both physical pop lanes independently
  // of late completion/ready. A hole in lane 1 costs at most that lane.
  wire [N-1:0] beyond = valid_i & ~(N'(1) << head_i) & ~(N'(1) << h1);
  wire [I-1:0] skip_to = encode_first(|(beyond & hi) ? (beyond & hi) : beyond);
  wire pop0 = pop0_i && !empty;
  wire pop1 = pop0 && pop1_i && (N > 1) && valid_i[h1];

  always_comb begin
    head_o = head_i;
    tail_o = tail_i;
    count_o = count_i;
    valid_o = valid_i;
    if (flush_i) begin
      head_o = '0;
      tail_o = '0;
      count_o = '0;
      valid_o = '0;
    end else if (partial_i) begin
      // Exclude both a retired prefix and a killed suffix. Do not assume
      // an age test on modulo ROB indices always selects a dense subset.
      head_o = |kept ? encode_first(first_mask) : head_i;
      tail_o = |kept ? succ(last) : head_i;
      count_o = C'($countones(kept));
      valid_o = kept;
    end else begin
      if (pop0) begin
        valid_o[head_i] = 1'b0;
        if (pop1) valid_o[h1] = 1'b0;
        head_o = (!pop1 && valid_i[h1] && (N > 1)) ? h1 : (|beyond ? skip_to : tail_i);
      end
      if (push0_o) valid_o[tail_i] = 1'b1;
      if (push1_o) valid_o[second_o] = 1'b1;
      if (push0_o || push1_o) tail_o = push1_o ? succ(second_o) : t1;
      count_o = count_i - C'(pop0) - C'(pop1) + C'(push0_o) + C'(push1_o);
    end
  end
endmodule
`endif
