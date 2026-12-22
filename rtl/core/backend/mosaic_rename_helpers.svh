// SPDX-License-Identifier: Apache-2.0
// Shared pure combinational helper functions for mosaic_rename and its
// single-thread / SMT rename engine submodules.
// Included inside module scope after localparam definitions.

/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off VARHIDDEN */
  function automatic logic [REN_TAG_W-1:0] next_tag(input logic [REN_TAG_W-1:0] tag);
    next_tag = tag == REN_TAG_W'(REN_ENTRIES-1) ? '0 : tag + REN_TAG_W'(1);
  endfunction
  function automatic logic [JIDX_W-1:0] journal_index(input int unsigned index);
    if ((REN_ROB & (REN_ROB - 1)) == 0) begin
      journal_index = JIDX_W'(index);
    end else begin
      journal_index = JIDX_W'(index >= REN_ROB ? index - REN_ROB : index);
    end
  endfunction
  // O(log2(REN_ENTRIES)) balanced binary tree find-first-set: returns {found, idx}.
  function automatic logic [REN_TAG_W:0] ffs_tree(input logic [REN_ENTRIES-1:0] vec);
    localparam int unsigned P2 = 1 << REN_TAG_W;
    logic [P2-1:0] v_cur;
    logic [REN_TAG_W-1:0] idx_cur [P2];
    v_cur = '0;
    v_cur[REN_ENTRIES-1:0] = vec;
    for (int unsigned i = 0; i < P2; i++) begin
      idx_cur[i] = REN_TAG_W'(i);
    end
    for (int unsigned lvl = 0; lvl < REN_TAG_W; lvl++) begin
      for (int unsigned i = 0; i < (P2 >> (lvl + 1)); i++) begin
        idx_cur[i] = v_cur[2*i] ? idx_cur[2*i] : idx_cur[2*i + 1];
        v_cur[i]   = v_cur[2*i] | v_cur[2*i + 1];
      end
    end
    ffs_tree = {v_cur[0], v_cur[0] ? idx_cur[0] : {REN_TAG_W{1'b0}}};
  endfunction
  // Rotating first-free scan starting at ptr via thermometer mask + O(log N) ffs_tree.
  function automatic logic [REN_TAG_W-1:0] scan_free(
      input logic [REN_ENTRIES-1:0] mask, input logic [REN_TAG_W-1:0] ptr);
    logic [REN_ENTRIES-1:0] hi_mask;
    logic [REN_TAG_W:0] hi_res, lo_res;
    hi_mask   = mask & ({REN_ENTRIES{1'b1}} << ptr);
    hi_res    = ffs_tree(hi_mask);
    lo_res    = ffs_tree(mask);
    scan_free = hi_res[REN_TAG_W] ? hi_res[REN_TAG_W-1:0]
                                  : (lo_res[REN_TAG_W] ? lo_res[REN_TAG_W-1:0] : {REN_TAG_W{1'b0}});
  endfunction
  // O(log2(REN_ENTRIES)) balanced adder-tree population count.
  function automatic logic [REN_TAG_W:0] count_free(input logic [REN_ENTRIES-1:0] mask);
    localparam int unsigned P2 = 1 << REN_TAG_W;
    logic [REN_TAG_W:0] acc [P2];
    for (int unsigned i = 0; i < P2; i++) begin
      acc[i] = (i < REN_ENTRIES) ? {{REN_TAG_W{1'b0}}, mask[i]} : '0;
    end
    for (int unsigned lvl = 0; lvl < REN_TAG_W; lvl++) begin
      for (int unsigned i = 0; i < (P2 >> (lvl + 1)); i++) begin
        acc[i] = acc[2*i] + acc[2*i + 1];
      end
    end
    count_free = acc[0];
  endfunction
  // Helpers for parallel O(log N) wide multi-lane rank-select free-list allocator.
  function automatic logic [3:0] popcnt8(input logic [7:0] v);
    logic [1:0] s0, s1, s2, s3;
    logic [2:0] t0, t1;
    s0 = {1'b0, v[0]} + {1'b0, v[1]};
    s1 = {1'b0, v[2]} + {1'b0, v[3]};
    s2 = {1'b0, v[4]} + {1'b0, v[5]};
    s3 = {1'b0, v[6]} + {1'b0, v[7]};
    t0 = {1'b0, s0} + {1'b0, s1};
    t1 = {1'b0, s2} + {1'b0, s3};
    popcnt8 = {1'b0, t0} + {1'b0, t1};
  endfunction
  function automatic logic [3:0] sat_add4(input logic [3:0] a, input logic [3:0] b);
    logic [4:0] sum;
    sum = {1'b0, a} + {1'b0, b};
    sat_add4 = sum[4] ? 4'hF : sum[3:0];
  endfunction
  function automatic logic [3:0] popcnt16_sat(input logic [15:0] v);
    popcnt16_sat = sat_add4(popcnt8(v[7:0]), popcnt8(v[15:8]));
  endfunction
  function automatic logic [2:0] nth_bit8(input logic [7:0] v, input logic [2:0] rank);
    logic [2:0] p [0:7];
    logic [1:0] s01, s23, s45;
    logic [7:1] m;
    s01 = {1'b0, v[0]} + {1'b0, v[1]};
    s23 = {1'b0, v[2]} + {1'b0, v[3]};
    s45 = {1'b0, v[4]} + {1'b0, v[5]};
    p[0] = 3'd0;
    p[1] = {2'b0, v[0]};
    p[2] = {1'b0, s01};
    p[3] = {1'b0, s01} + {2'b0, v[2]};
    p[4] = {1'b0, s01} + {1'b0, s23};
    p[5] = p[4] + {2'b0, v[4]};
    p[6] = p[4] + {1'b0, s45};
    p[7] = p[6] + {2'b0, v[6]};
    for (int unsigned b = 1; b < 8; b++) begin
      m[b] = v[b] && (p[b] == rank);
    end
    nth_bit8 = {m[4] | m[5] | m[6] | m[7],
                m[2] | m[3] | m[6] | m[7],
                m[1] | m[3] | m[5] | m[7]};
  endfunction

  function automatic logic [REN_GEN_W-1:0] zext_gen(input logic [EFF_GEN_W-1:0] g);
    logic [REN_GEN_W-1:0] res;
    res = '0;
    res[EFF_GEN_W-1:0] = g;
    zext_gen = res;
  endfunction
  function automatic logic gen_eq_ext(
      input logic [REN_GEN_W-1:0] ext_g, input logic [EFF_GEN_W-1:0] int_g);
    gen_eq_ext = (ext_g == zext_gen(int_g));
  endfunction
/* verilator lint_on VARHIDDEN */
/* verilator lint_on UNUSEDSIGNAL */
