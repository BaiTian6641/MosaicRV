// SPDX-License-Identifier: Apache-2.0
// Inductive transition contract: the state argument ranges over ALL circular
// well-formed states, including full spans with holes, not just dense FIFOs.
module w26_lq_ring #(parameter integer N=32);
  localparam integer I = $clog2(N), C = $clog2(N+1);
  (* anyconst *) reg [I-1:0] h,t;
  (* anyconst *) reg [N-1:0] live, keep;
  (* anyconst *) reg flush, partial, dual, a, b, x, y;
  wire [C-1:0] n=C'($countones(live));
  wire [I-1:0] hd,td,p1;
  wire [C-1:0] nd;
  wire [N-1:0] next_live;
  wire r0,r1,w0,w1;
  mosaic_lq_ring #(.N(N)) dut(
    .head_i(h), .tail_i(t), .count_i(n), .valid_i(live), .keep_i(keep),
    .flush_i(flush), .partial_i(partial), .dual_i(dual),
    .alloc0_i(a), .alloc1_i(b), .pop0_i(x), .pop1_i(y),
    .ready0_o(r0), .ready1_o(r1), .push0_o(w0), .push1_o(w1),
    .second_o(p1), .head_o(hd), .tail_o(td), .count_o(nd), .valid_o(next_live)
  );

  function automatic [I-1:0] inc(input [I-1:0] p);
    inc=(p==N-1)?0:p+1'b1;
  endfunction
  function automatic [I-1:0] dec(input [I-1:0] p);
    dec=(p==0)?I'(N-1):p-1'b1;
  endfunction
  function automatic [C-1:0] dist_h(input [I-1:0] p, base);
    dist_h=p>=base ? C'(p)-C'(base) : C'(N)-C'(base)+C'(p);
  endfunction
  function automatic [N-1:0] arc(input [I-1:0] first,after);
    for (integer j=0; j<N; j=j+1)
      arc[j]=(first<after) ? (j>=first && j<after) : (j>=first || j<after);
  endfunction

  wire [C-1:0] free_slots=live==0 ? C'(N) : dist_h(h,t);
  wire [I-1:0] h1=inc(h);
  wire pop0=x && live[h];
  wire pop1=pop0 && y && live[h1];
  wire [N-1:0] removed=(N'(pop0)<<h) | (N'(pop1)<<h1);
  wire [N-1:0] inserts=(N'(w0)<<t) | (N'(w1)<<p1);
  wire [N-1:0] surviving=flush ? 0 : partial ? (live&keep) : (live&~removed);
  wire [I-1:0] observed_head =
`ifdef OLD_RING
      partial && !flush ? h :
`endif
      hd;
  wire [I-1:0] observed_tail =
`ifdef DENSE_REBASE
      partial && !flush ? I'(hd+nd) :
`endif
      td;
  always @* begin
    assume(h<N && t<N);
    if (live==0) assume(h==t);
    else begin
      assume(live[h] && live[dec(t)]);
      assume(!(live & ~arc(h,t)));
    end

    assert(r0 == (!flush && !partial && free_slots>=1));
    assert(r1 == (!flush && !partial && dual && free_slots>=2));
    assert(w0 == (a && r0) && w1 == (b && r1));
    assert(p1 == (w0 ? inc(t) : t));
    assert(!(inserts & live));
    assert(!(w0 && w1 && t==p1));
    assert(next_live == (surviving|inserts));
    if (N<=12) assert(nd == C'($countones(next_live)));
    // For N=32 split the cardinality lemma into four disjoint octets.
    // The two pops and the two pushes are distinct within each set, and
    // inserts are disjoint from all live bits (proved above).
    if (N==32 && !flush && !partial) begin
      for (integer k=0;k<4;k=k+1) begin
        assert($countones(8'(next_live>>(8*k))) + $countones(8'(removed>>(8*k))) ==
               $countones(8'(live>>(8*k))) + $countones(8'(inserts>>(8*k))));
      end
      assert($countones(inserts)==(32'(w0)+32'(w1)));
      assert($countones(removed)==(32'(pop0)+32'(pop1)));
    end
    assert(observed_head<N && observed_tail<N);
    if (next_live==0) assert(observed_head==observed_tail);
    else begin
      assert(next_live[observed_head]);
      assert(next_live[dec(observed_tail)]);
      assert(!(next_live & ~arc(observed_head,observed_tail)));
    end
    if (flush) assert(!hd && !td && !nd && !next_live);
    else if (partial) assert(nd==C'($countones(live&keep)));
    else begin
      assert(nd == n - C'(pop0) - C'(pop1) + C'(w0) + C'(w1));
      assert(td == (w0&&w1 ? inc(inc(t)) : w0||w1 ? inc(t) : t));
      if (pop0 && !w0 && !w1) assert(nd<n);
    end
    // Every survivor stays between the same two extrema in OLD queue order.
    // Pointers cannot arbitrarily rotate a sparse or a full ring.
    if (|surviving) begin
      assert(surviving[observed_head]);
      for (integer j=0; j<N; j=j+1) if (surviving[j]) begin
        assert(dist_h(observed_head,h) <= dist_h(I'(j),h));
        if (partial) assert(dist_h(I'(j),h) <= dist_h(dec(observed_tail),h));
      end
    end else if (|inserts) assert(hd==t);
    cover(!flush && partial && h==0 && live==7 && next_live==5 && hd==0 && td==3);
    cover(!flush && partial && h==N-1 && live[N-1] && !keep[N-1] && next_live[0] && hd==0);
    cover(!flush && !partial && pop0 && pop1 && w0 && w1 && t==N-1);
    cover(!flush && !partial && h==t && live!=0 && n<N && pop0 && !r0);
  end
endmodule
