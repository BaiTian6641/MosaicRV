// Register rename: independent allocation/commit widths, oldest-first lanes.
// Integer and FP maps share the physical free pool; f0 is not integer x0.
// Groups preflight both physical tags and undo slots before any lane changes.
// Sources see the youngest OLDER same-namespace producer (j < lane), not-ready.
// WAW old mappings and commit releases follow the preceding OLDER prefix.
// Checkpoints sample the pre-edge committed boundary; same-edge allocations are
// younger and journalled. Squash restores via O(1) per-tag undo snapshots and
// committed maps (no combinational journal unwind); branch mispredict restores
// via O(1) branch checkpoint RAT + free-list bitmask; full flush restores from
// committed maps while retaining allocation generations to reject stale results.
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
localparam int unsigned REN_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned REN_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned REN_GEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned REN_BANKS = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
localparam int unsigned REN_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
localparam int unsigned REN_ARCH_REGS = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS;
localparam int unsigned REN_ROB = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned REN_JLEN_W = $clog2(REN_ROB + 1);

module mosaic_rename #(
    parameter int unsigned LANES = mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH,
    parameter int unsigned COMMIT_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    parameter int unsigned EXTRA_WB = 0,
    parameter int unsigned NUM_BR_CKPT = 0,
    localparam int unsigned EWB_N = (EXTRA_WB > 0) ? EXTRA_WB : 1,
    localparam int unsigned CKPT_ID_W = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned CKPT_N = (NUM_BR_CKPT > 0) ? NUM_BR_CKPT : 1
) (
    input logic clk, rst,
    input logic alloc_req [0:LANES-1],
    input logic [4:0] alloc_rd [0:LANES-1],
    input logic alloc_is_fp [0:LANES-1],
    output logic alloc_accepted [0:LANES-1],
    output logic alloc_exhausted [0:LANES-1],
    output logic alloc_squashed [0:LANES-1],
    output logic alloc_is_x0 [0:LANES-1],
    output logic alloc_new_valid [0:LANES-1],
    output logic [REN_TAG_W-1:0] alloc_new_tag [0:LANES-1],
    output logic [REN_GEN_W-1:0] alloc_new_gen [0:LANES-1],
    output logic alloc_old_valid [0:LANES-1],
    output logic [REN_TAG_W-1:0] alloc_old_tag [0:LANES-1],
    output logic [REN_GEN_W-1:0] alloc_old_gen [0:LANES-1],
    input logic alloc_bias_en,
    input logic [REN_BANK_W-1:0] alloc_bias_bank [0:LANES-1],
    input logic alloc_bias_mod_en_i = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [LANES-1:0] alloc_zero_idiom_i = '0,
    input logic [LANES-1:0] alloc_mv_en_i = '0,
    input logic [LANES*5-1:0] alloc_mv_src_i = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic [4:0] rs_addr [0:3*LANES-1],
    input logic rs_is_fp [0:3*LANES-1],
    output logic rs_is_x0 [0:3*LANES-1],
    output logic rs_ready [0:3*LANES-1],
    output logic rs_bypass [0:3*LANES-1],
    output logic [REN_TAG_W-1:0] rs_tag [0:3*LANES-1],
    output logic [REN_GEN_W-1:0] rs_gen [0:3*LANES-1],
    input logic wb_valid,
    input logic [REN_TAG_W-1:0] wb_tag,
    input logic [REN_GEN_W-1:0] wb_gen,
    output logic wb_accepted, wb_stale, wb_duplicate,
    input logic wb1_valid = 1'b0,
    input logic [REN_TAG_W-1:0] wb1_tag = {REN_TAG_W{1'b0}},
    input logic [REN_GEN_W-1:0] wb1_gen = {REN_GEN_W{1'b0}},
    output logic wb1_accepted, wb1_stale, wb1_duplicate,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [EWB_N-1:0] wbx_valid = '0,
    input logic [EWB_N*REN_TAG_W-1:0] wbx_tag = '0,
    input logic [EWB_N*REN_GEN_W-1:0] wbx_gen = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [EWB_N-1:0] wbx_accepted, wbx_stale, wbx_duplicate,
    input logic free_valid,
    input logic [REN_TAG_W-1:0] free_tag,
    input logic [REN_GEN_W-1:0] free_gen,
    output logic free_accepted, free_stale, free_double,
    input logic commit_valid [0:COMMIT_LANES-1],
    input logic [4:0] commit_rd [0:COMMIT_LANES-1],
    input logic commit_is_fp [0:COMMIT_LANES-1],
    input logic [REN_TAG_W-1:0] commit_tag [0:COMMIT_LANES-1],
    input logic [REN_GEN_W-1:0] commit_gen [0:COMMIT_LANES-1],
    output logic commit_accepted [0:COMMIT_LANES-1],
    output logic commit_x0_dropped [0:COMMIT_LANES-1],
    input logic ckpt_valid, squash, flush_restore,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [LANES-1:0] br_ckpt_take_i = '0,
    input logic [LANES*CKPT_ID_W-1:0] br_ckpt_id_i = '0,
    input logic br_rec_valid_i = 1'b0,
    input logic [CKPT_ID_W-1:0] br_rec_id_i = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic squash_accepted, squash_underflow, squash_not_committed,
    output logic ckpt_committed, journal_overflow,
    output logic [REN_TAG_W:0] free_count,
    output logic [REN_JLEN_W-1:0] journal_free_count,
    output logic [REN_ENTRIES-1:0] dbg_free_mask, dbg_gen_valid, dbg_wb_done,
    output logic [REN_ENTRIES*REN_GEN_W-1:0] dbg_tag_gen,
    output logic [REN_ARCH_REGS*(REN_TAG_W+REN_GEN_W)-1:0] dbg_spec_map, dbg_cmt_map,
    output logic [REN_ARCH_REGS*(REN_TAG_W+REN_GEN_W)-1:0] dbg_spec_map_fp, dbg_cmt_map_fp,
    output logic [REN_JLEN_W-1:0] dbg_j_len
);
  localparam int unsigned ROW_W = (REN_ENTRIES / REN_BANKS <= 1) ? 1 : $clog2(REN_ENTRIES / REN_BANKS);
  localparam int unsigned JIDX_W = (REN_ROB <= 1) ? 1 : $clog2(REN_ROB);
  localparam int unsigned MAP_W = REN_TAG_W + REN_GEN_W;
  localparam int unsigned JSEQ_W = REN_JLEN_W + 2;
  localparam int unsigned POP_IDX_W = (COMMIT_LANES <= 1) ? 1 : $clog2(COMMIT_LANES);
  localparam int unsigned BANK_OH_W = 1 << REN_BANK_W;
  localparam int unsigned BANK_STRIDE = 1 << ROW_W;
  localparam int unsigned B_P2 = (BANK_STRIDE < 8) ? 8 : BANK_STRIDE;
  localparam int unsigned B_CHUNKS = B_P2 >> 3;
  localparam int unsigned B_CIDX_W = (B_CHUNKS <= 1) ? 1 : $clog2(B_CHUNKS);
  localparam int unsigned SLICE_N = REN_BANKS + 1;
  localparam int unsigned SLICE_P2 = (SLICE_N <= 2) ? 2 : ((SLICE_N <= 4) ? 4 : ((SLICE_N <= 8) ? 8 : ((SLICE_N <= 16) ? 16 : 32)));
  localparam int unsigned SLICE_LOG = $clog2(SLICE_P2);
  localparam int unsigned LANE_P2 = (LANES <= 1) ? 1 : ((LANES <= 2) ? 2 : ((LANES <= 4) ? 4 : ((LANES <= 8) ? 8 : 16)));
  localparam int unsigned LANE_LOG = (LANE_P2 <= 1) ? 0 : $clog2(LANE_P2);
  generate
    if (LANES < 1 || LANES > 10 || COMMIT_LANES < 1 || COMMIT_LANES > 12) begin : g_bad_lanes
      mosaic_rename_contract_violation u_lanes();
    end
    if (REN_ENTRIES % REN_BANKS != 0 || (1 << REN_TAG_W) < REN_ENTRIES ||
        (1 << REN_BANK_W) < REN_BANKS || ROW_W + REN_BANK_W != REN_TAG_W ||
        REN_ARCH_REGS != 32 || (1 << (REN_TAG_W+1)) <= REN_ENTRIES) begin : g_bad_geometry
      mosaic_rename_contract_violation u_geometry();
    end
  endgenerate

  logic [REN_TAG_W-1:0] spec_map [REN_ARCH_REGS], spec_map_q [REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] spec_gen [REN_ARCH_REGS], spec_gen_q [REN_ARCH_REGS];
  logic [REN_TAG_W-1:0] cmt_map [REN_ARCH_REGS], cmt_map_q [REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] cmt_gen [REN_ARCH_REGS], cmt_gen_q [REN_ARCH_REGS];
  logic [REN_TAG_W-1:0] spec_map_fp [REN_ARCH_REGS], spec_map_fp_q [REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] spec_gen_fp [REN_ARCH_REGS], spec_gen_fp_q [REN_ARCH_REGS];
  logic [REN_TAG_W-1:0] cmt_map_fp [REN_ARCH_REGS], cmt_map_fp_q [REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] cmt_gen_fp [REN_ARCH_REGS], cmt_gen_fp_q [REN_ARCH_REGS];
  logic [REN_ENTRIES-1:0] free_bits, free_q, gen_valid, genv_q, wb_done, wbd_q;
  logic [REN_ENTRIES-1:0] cmt_owned, cmt_owned_q;
  logic [REN_GEN_W-1:0] gen [REN_ENTRIES], gen_q [REN_ENTRIES], gen_next_c [REN_ENTRIES];
  logic [REN_TAG_W-1:0] alloc_ptr, alloc_ptr_q;
  // Compact FIFO of live uncommitted (tag, gen) pairs for retirement drain only;
  // squash recovery uses O(1) per-tag undo snapshots (u_live/u_prev_*) with zero
  // combinational journal-unwind loop.
  logic [REN_TAG_W-1:0] j_tag [REN_ROB];
  logic [REN_GEN_W-1:0] j_gen [REN_ROB];
  logic [REN_ENTRIES-1:0] u_live, u_live_base, u_live_q;
  logic [REN_ENTRIES-1:0] u_prev_valid, u_prev_wb;
  logic [REN_GEN_W-1:0] u_prev_gen [REN_ENTRIES];
  logic [REN_ENTRIES-1:0] u_cap_mask_c;
  logic [JIDX_W-1:0] j_head, j_head_q;
  logic [REN_JLEN_W-1:0] j_len, j_len_q;
  logic ckpt_seen, ckpt_at_boundary, j_overflow, j_overflow_q;
  logic j_push [0:LANES-1];
  logic [JIDX_W-1:0] j_idx [0:LANES-1];
  logic j_empty_now, spec_eq_cmt;
  logic br_rec_eff;
  logic [JSEQ_W-1:0] j_head_seq, j_head_seq_q, j_tail_pre_alloc_c;
  logic [REN_JLEN_W-1:0] rec_squash_cnt_c;
  logic [REN_TAG_W-1:0] rec_spec_map_c [REN_ARCH_REGS], rec_spec_map_fp_c [REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] rec_spec_gen_c [REN_ARCH_REGS], rec_spec_gen_fp_c [REN_ARCH_REGS];
  logic [REN_ENTRIES-1:0] same_cycle_free_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [REN_TAG_W-1:0] post_map_c [0:LANES-1][REN_ARCH_REGS], post_map_fp_c [0:LANES-1][REN_ARCH_REGS];
  logic [REN_GEN_W-1:0] post_gen_c [0:LANES-1][REN_ARCH_REGS], post_gen_fp_c [0:LANES-1][REN_ARCH_REGS];
  logic [JSEQ_W-1:0] post_j_seq_c [0:LANES-1];
  logic [REN_ENTRIES-1:0] post_free_c [0:LANES-1];
  logic [REN_ENTRIES-1:0] rec_free_bits_c, rec_free_no_since_c;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic [REN_ENTRIES-1:0] bias_bank_mask [0:LANES-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic wants_tag [0:LANES-1];
  logic [LANES-1:0] alloc_zero_eff, alloc_mv_eff;
  logic [REN_TAG_W-1:0] mv_tag_c [0:LANES-1];
  logic [REN_GEN_W-1:0] mv_gen_c [0:LANES-1];
  logic group_prefix, group_enough, alloc_blocked;
  int unsigned group_need;
  logic [REN_TAG_W-1:0] cmt_old_tag [0:COMMIT_LANES-1];
  logic [REN_GEN_W-1:0] cmt_old_gen [0:COMMIT_LANES-1];
  logic commit_supersedes [0:COMMIT_LANES-1];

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

  always_comb begin : gen_next_prep
    for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
      gen_next_c[t] = gen_valid[t] ? (gen[t] + REN_GEN_W'(1)) : '0;
    end
  end

  assign free_count = count_free(free_bits);
  assign br_rec_eff = (NUM_BR_CKPT > 0) && br_rec_valid_i && !flush_restore && !squash;
  assign j_empty_now = (ckpt_valid && !squash) || flush_restore || squash_accepted;
  // Conservative: same-cycle retire slots/tags are not used by allocation.
  assign journal_free_count = j_empty_now ? REN_JLEN_W'(REN_ROB) : REN_JLEN_W'(REN_ROB) - j_len;
  assign alloc_blocked = squash || flush_restore || br_rec_eff;
  always_comb begin : group_preflight
    group_need = 0;
    group_prefix = 1'b1;
    for (int unsigned k = 0; k < LANES; k++) begin
      logic elim_k;
      elim_k = !alloc_is_fp[k] && (alloc_rd[k] != 5'd0) &&
               (alloc_zero_idiom_i[k] || alloc_mv_en_i[k]);
      wants_tag[k] = alloc_req[k] && (alloc_is_fp[k] || ((alloc_rd[k] != 5'd0) && !elim_k));
      group_need += int'(wants_tag[k]);
      if (k > 0 && alloc_req[k] && !alloc_req[k-1]) group_prefix = 1'b0;
    end
    group_enough = group_need <= int'(free_count) && group_need <= int'(journal_free_count);
`ifdef MOSAIC_RENAME_MUTANT_JOURNAL_NO_RETIRE_FREE
    // Keep this control's historical clamp/overflow behavior: the deliberately
    // undrained journal does not backpressure before the overflow is exposed.
    group_enough = group_need <= int'(free_count);
`endif
    // The I-032 preference is per lane: each allocation lane of the group
    // carries the home bank of *its own* allocation-time cluster affinity
    // (dispatch exports one bank per lane), so a two-lane group whose lanes
    // target different clusters is biased to two different banks.
    for (int unsigned k = 0; k < LANES; k++) begin
      logic [BANK_OH_W-1:0] bank_oh;
      bank_oh = {{(BANK_OH_W-1){1'b0}}, 1'b1} << alloc_bias_bank[k];
      bias_bank_mask[k] = '0;
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        bias_bank_mask[k][t] = alloc_bias_mod_en_i
            ? bank_oh[t % REN_BANKS]
            : bank_oh[t >> ROW_W];
      end
    end
  end

  generate
    if (LANES <= 2) begin : g_alloc_narrow
      always_comb begin : allocation
        logic [REN_ENTRIES-1:0] available, search;
        logic [REN_TAG_W-1:0] ptr;
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
        logic [REN_TAG_W-1:0] unbiased;
`endif
        logic enough;
        available = free_bits;
        ptr = alloc_ptr;
        for (int unsigned k = 0; k < LANES; k++) begin
          enough = group_enough;
`ifdef MOSAIC_RENAME_MUTANT_BIAS_DEADLOCK
          enough = enough && !(alloc_bias_en && (free_bits & bias_bank_mask[k]) == '0);
`elsif MOSAIC_RENAME_MUTANT_NO_EXHAUST_CHECK
          enough = 1'b1;
`elsif MOSAIC_RENAME_MUTANT_NONATOMIC_GROUP
          enough = free_count != 0 || alloc_rd[k] == 0;
`endif
          alloc_squashed[k] = alloc_req[k] && alloc_blocked;
          alloc_is_x0[k] = alloc_req[k] && alloc_rd[k] == 0 && !alloc_is_fp[k] && !alloc_blocked;
          alloc_accepted[k] = alloc_req[k] && group_prefix && !alloc_blocked && enough;
          alloc_exhausted[k] = alloc_req[k] && group_prefix && !alloc_blocked && group_need != 0 && !enough;
`ifdef MOSAIC_RENAME_MUTANT_NO_EXHAUST_CHECK
          alloc_exhausted[k] = 1'b0;
`endif
`ifdef MOSAIC_RENAME_MUTANT_GROUP2_ONLY
          if (k >= 2) alloc_accepted[k] = 1'b0;
`endif
          alloc_new_valid[k] = alloc_accepted[k] && wants_tag[k];
`ifdef MOSAIC_RENAME_MUTANT_X0_ALLOC
          alloc_new_valid[k] = alloc_accepted[k];
`endif
          search = available;
          if (alloc_bias_en && (available & bias_bank_mask[k]) != '0) search = available & bias_bank_mask[k];
`ifdef MOSAIC_RENAME_MUTANT_BIAS_UNRELEASED
          if (k == 0 && alloc_bias_en) search = bias_bank_mask[k];
`endif
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
          unbiased = scan_free(available, ptr);
`endif
          alloc_new_tag[k] = scan_free(search, ptr);
`ifdef MOSAIC_RENAME_MUTANT_SAME_TAG_LANE1
          if (k == 1) alloc_new_tag[k] = alloc_new_tag[0];
`endif
          alloc_new_gen[k] = gen_next_c[alloc_new_tag[k]];
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
          if (k == 0) alloc_new_gen[k] = gen_next_c[unbiased];
`endif
          alloc_old_valid[k] = alloc_new_valid[k];
          alloc_old_tag[k] = alloc_is_fp[k] ? spec_map_fp[alloc_rd[k]] : spec_map[alloc_rd[k]];
          alloc_old_gen[k] = alloc_is_fp[k] ? spec_gen_fp[alloc_rd[k]] : spec_gen[alloc_rd[k]];
          for (int unsigned j = 0; j < k; j++) begin
            if (alloc_new_valid[j] && alloc_rd[j] == alloc_rd[k] && alloc_is_fp[j] == alloc_is_fp[k]) begin
`ifndef MOSAIC_RENAME_MUTANT_WAW_OLD_FROM_MAP
              alloc_old_tag[k] = alloc_new_tag[j];
              alloc_old_gen[k] = alloc_new_gen[j];
`endif
            end
          end
          // Scan progression follows requested tagged lanes even on a refusal.
          if (wants_tag[k]) begin
            available[alloc_new_tag[k]] = 1'b0;
            ptr = next_tag(alloc_new_tag[k]);
          end
        end
      end
    end else begin : g_alloc_wide
      // Single-pass unified parallel bank-rank allocator (zero serial lane-to-lane
      // scan_free chain, zero 2-pass bias->fallback serialization):
      //   1. Each bank b computes its compact free vector, popcount, biased demand
      //      need[b], biased consumption used[b] = min(need[b], cnt[b]), and
      //      leftover[b] = cnt[b] - used[b] in parallel.
      //   2. A single tiny Kogge-Stone prefix sum across REN_BANKS+1 slices orders
      //      all fallback slots (exact rotating scan from alloc_ptr when unbiased;
      //      exact disjoint leftover tags when biased).
      //   3. Every lane k selects its target (bank, rank) and runs ONE tiny local
      //      nth_bit8 lookup in parallel.
      always_comb begin : allocation_wide
        localparam int unsigned BPS_W = (B_CHUNKS + 1) * 4;
        localparam int unsigned SPAY_W = 1 + REN_BANK_W + B_P2 + BPS_W + 4;
        logic use_mod;
        logic [B_P2-1:0] bank_vec [0:REN_BANKS-1];
        logic [BPS_W-1:0] bank_psum_p [0:REN_BANKS-1];
        logic [3:0] bank_cnt [0:REN_BANKS-1];
        logic [3:0] bank_used [0:REN_BANKS-1];
        logic [3:0] bank_left [0:REN_BANKS-1];
        logic [REN_BANK_W-1:0] ptr_bank;
        logic [ROW_W-1:0] ptr_row;
        logic [B_P2-1:0] ptr_bvec, therm_row, hi_ptr_vec, lo_ptr_vec;
        logic [BPS_W-1:0] hi_ptr_psum_p, lo_ptr_psum_p;
        logic [REN_BANK_W-1:0] s_bank [0:SLICE_P2-1];
        logic [B_P2-1:0] s_vec [0:SLICE_P2-1];
        logic [BPS_W-1:0] s_psum [0:SLICE_P2-1];
        logic [3:0] s_off [0:SLICE_P2-1];
        logic [3:0] s_ps [0:SLICE_P2-1];
        logic [3:0] s_ps_nxt [0:SLICE_P2-1];
        logic [3:0] s_excl [0:SLICE_P2];
        logic [LANES-1:0] bias_hit;
        logic [3:0] brank [0:LANES-1];
        logic enough;

        use_mod = alloc_bias_en && alloc_bias_mod_en_i;

        // 1. Parallel per-bank compact free vectors, counts, and biased usage/leftover.
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          logic [3:0] p_run, need_b;
          logic [15:0] nmask;
          bank_vec[b] = '0;
          for (int unsigned r = 0; r < BANK_STRIDE; r++) begin
            int unsigned t_lin, t_mod;
            t_lin = (b << ROW_W) + r;
            t_mod = r * REN_BANKS + b;
            bank_vec[b][r] = use_mod
                ? ((t_mod < REN_ENTRIES) ? free_bits[t_mod] : 1'b0)
                : ((t_lin < REN_ENTRIES) ? free_bits[t_lin] : 1'b0);
          end
          p_run = 4'd0;
          bank_psum_p[b] = '0;
          bank_psum_p[b][3:0] = 4'd0;
          for (int unsigned c = 0; c < B_CHUNKS; c++) begin
            p_run = sat_add4(p_run, popcnt8(bank_vec[b][8*c +: 8]));
            bank_psum_p[b][(c+1)*4 +: 4] = p_run;
          end
          bank_cnt[b] = p_run;
          nmask = 16'd0;
          for (int unsigned k = 0; k < LANES; k++) begin
            nmask[k] = alloc_bias_en && wants_tag[k] && (alloc_bias_bank[k] == REN_BANK_W'(b));
          end
          need_b       = popcnt16_sat(nmask);
          bank_used[b] = (need_b < bank_cnt[b]) ? need_b : bank_cnt[b];
          bank_left[b] = bank_cnt[b] - bank_used[b];
        end

        // 2. Rotating pointer split on ptr_bank + single Kogge-Stone over SLICE_N banks.
        ptr_bank  = REN_BANK_W'(alloc_ptr >> ROW_W);
        ptr_row   = alloc_ptr[ROW_W-1:0];
        ptr_bvec  = (int'(ptr_bank) < REN_BANKS) ? bank_vec[ptr_bank] : '0;
        therm_row = ({B_P2{1'b1}} << ptr_row);
        hi_ptr_vec = ptr_bvec & therm_row;
        lo_ptr_vec = ptr_bvec & ~therm_row;
        begin : b_ptr_ps
          logic [3:0] phr, plr;
          phr = 4'd0;
          plr = 4'd0;
          hi_ptr_psum_p = '0;
          lo_ptr_psum_p = '0;
          for (int unsigned c = 0; c < B_CHUNKS; c++) begin
            phr = sat_add4(phr, popcnt8(hi_ptr_vec[8*c +: 8]));
            plr = sat_add4(plr, popcnt8(lo_ptr_vec[8*c +: 8]));
            hi_ptr_psum_p[(c+1)*4 +: 4] = phr;
            lo_ptr_psum_p[(c+1)*4 +: 4] = plr;
          end
        end

        for (int unsigned s = 0; s < SLICE_P2; s++) begin
          s_bank[s] = '0;
          s_vec[s]  = '0;
          s_psum[s] = '0;
          s_off[s]  = 4'd0;
          s_ps[s]   = 4'd0;
        end
        // Slice 0: ptr_bank (upper part when unbiased, full leftover when biased).
        s_bank[0] = ptr_bank;
        s_vec[0]  = alloc_bias_en ? ptr_bvec : hi_ptr_vec;
        s_psum[0] = alloc_bias_en ? ((int'(ptr_bank) < REN_BANKS) ? bank_psum_p[ptr_bank] : '0) : hi_ptr_psum_p;
        s_off[0]  = alloc_bias_en ? ((int'(ptr_bank) < REN_BANKS) ? bank_used[ptr_bank] : 4'd0) : 4'd0;
        s_ps[0]   = alloc_bias_en ? ((int'(ptr_bank) < REN_BANKS) ? bank_left[ptr_bank] : 4'd0) : hi_ptr_psum_p[B_CHUNKS*4 +: 4];
        // Slices 1..REN_BANKS-1: remaining banks in rotating order.
        for (int unsigned s = 1; s < REN_BANKS; s++) begin
          logic [REN_BANK_W-1:0] b_rot;
          int unsigned b_sum;
          b_sum = int'(ptr_bank) + s;
          b_rot = REN_BANK_W'((b_sum >= REN_BANKS) ? (b_sum - REN_BANKS) : b_sum);
          s_bank[s] = b_rot;
          s_vec[s]  = (int'(b_rot) < REN_BANKS) ? bank_vec[b_rot]    : '0;
          s_psum[s] = (int'(b_rot) < REN_BANKS) ? bank_psum_p[b_rot] : '0;
          s_off[s]  = alloc_bias_en ? ((int'(b_rot) < REN_BANKS) ? bank_used[b_rot] : 4'd0) : 4'd0;
          s_ps[s]   = alloc_bias_en ? ((int'(b_rot) < REN_BANKS) ? bank_left[b_rot] : 4'd0)
                                    : ((int'(b_rot) < REN_BANKS) ? bank_cnt[b_rot]  : 4'd0);
        end
        // Slice REN_BANKS: lower wrap part of ptr_bank (unbiased only).
        s_bank[REN_BANKS] = ptr_bank;
        s_vec[REN_BANKS]  = alloc_bias_en ? '0 : lo_ptr_vec;
        s_psum[REN_BANKS] = alloc_bias_en ? '0 : lo_ptr_psum_p;
        s_off[REN_BANKS]  = 4'd0;
        s_ps[REN_BANKS]   = alloc_bias_en ? 4'd0 : lo_ptr_psum_p[B_CHUNKS*4 +: 4];

        for (int unsigned stg = 0; stg < SLICE_LOG; stg++) begin
          for (int unsigned s = 0; s < SLICE_P2; s++) begin
            if (s >= (1 << stg)) begin
              s_ps_nxt[s] = sat_add4(s_ps[s], s_ps[s - (1 << stg)]);
            end else begin
              s_ps_nxt[s] = s_ps[s];
            end
          end
          for (int unsigned s = 0; s < SLICE_P2; s++) s_ps[s] = s_ps_nxt[s];
        end
        s_excl[0] = 4'd0;
        for (int unsigned s = 0; s < SLICE_P2; s++) s_excl[s+1] = s_ps[s];

        // 3. Per-lane bias-hit test (parallel popcount) and unified single-pass select.
        for (int unsigned k = 0; k < LANES; k++) begin
          logic [15:0] bmask;
          logic [REN_BANK_W-1:0] bk;
          bk    = alloc_bias_bank[k];
          bmask = 16'd0;
          for (int unsigned j = 0; j < k; j++) begin
            bmask[j] = wants_tag[j] && (alloc_bias_bank[j] == bk);
          end
          brank[k]    = popcnt16_sat(bmask);
          bias_hit[k] = alloc_bias_en && wants_tag[k] && (int'(bk) < REN_BANKS) &&
                        (brank[k] < bank_cnt[bk]);
        end

        for (int unsigned k = 0; k < LANES; k++) begin
          logic [15:0] fmask;
          logic [3:0] fb_rank;
          logic [SPAY_W-1:0] stree [0:SLICE_P2-1];
          logic fb_found, sel_found;
          logic [REN_BANK_W-1:0] fb_bank, sel_bank, bk;
          logic [B_P2-1:0] fb_vec, sel_vec;
          logic [BPS_W-1:0] fb_psum, sel_psum;
          logic [3:0] fb_tr, sel_tr;
          logic [7:0] sel_byte;
          logic [2:0] sel_loc;
          logic [B_CIDX_W-1:0] sel_bc;
          logic [ROW_W-1:0] sel_row;

          bk    = alloc_bias_bank[k];
          fmask = 16'd0;
          for (int unsigned j = 0; j < k; j++) begin
            fmask[j] = wants_tag[j] && !bias_hit[j];
          end
          fb_rank = popcnt16_sat(fmask);

          for (int unsigned s = 0; s < SLICE_P2; s++) begin
            logic shit;
            logic [3:0] s_tr;
            shit = (s < SLICE_N) && (s_excl[s] <= fb_rank) && (fb_rank < s_excl[s+1]);
            s_tr = s_off[s] + (fb_rank - s_excl[s]);
            stree[s] = shit ? {1'b1, s_bank[s], s_vec[s], s_psum[s], s_tr} : '0;
          end
          for (int unsigned lvl = 0; lvl < SLICE_LOG; lvl++) begin
            for (int unsigned i = 0; i < (SLICE_P2 >> (lvl + 1)); i++) begin
              stree[i] = stree[2*i] | stree[2*i + 1];
            end
          end
          {fb_found, fb_bank, fb_vec, fb_psum, fb_tr} = stree[0];

          sel_found = bias_hit[k] ? 1'b1 : fb_found;
          sel_bank  = bias_hit[k] ? bk : fb_bank;
          sel_vec   = bias_hit[k] ? ((int'(bk) < REN_BANKS) ? bank_vec[bk]    : '0) : fb_vec;
          sel_psum  = bias_hit[k] ? ((int'(bk) < REN_BANKS) ? bank_psum_p[bk] : '0) : fb_psum;
          sel_tr    = bias_hit[k] ? brank[k] : fb_tr;

          sel_byte = 8'd0;
          sel_loc  = 3'd0;
          sel_bc   = '0;
          for (int unsigned c = 0; c < B_CHUNKS; c++) begin
            logic [3:0] bc_lo, bc_hi;
            logic bhit;
            bc_lo = sel_psum[c*4 +: 4];
            bc_hi = sel_psum[(c+1)*4 +: 4];
            bhit  = (bc_lo <= sel_tr) && (sel_tr < bc_hi);
            sel_byte = sel_byte | (bhit ? sel_vec[8*c +: 8] : 8'd0);
            sel_loc  = sel_loc  | (bhit ? 3'(sel_tr - bc_lo) : 3'd0);
            sel_bc   = sel_bc   | (bhit ? B_CIDX_W'(c)       : '0);
          end
          if (B_CHUNKS > 1) begin
            sel_row = ROW_W'({sel_bc, nth_bit8(sel_byte, sel_loc)});
          end else begin
            sel_row = ROW_W'(nth_bit8(sel_byte, sel_loc));
          end

          // 4. Lane outputs, handshakes, generations, and WAW old mappings.
          enough = group_enough;
`ifdef MOSAIC_RENAME_MUTANT_BIAS_DEADLOCK
          enough = enough && !(alloc_bias_en && (free_bits & bias_bank_mask[k]) == '0);
`elsif MOSAIC_RENAME_MUTANT_NO_EXHAUST_CHECK
          enough = 1'b1;
`elsif MOSAIC_RENAME_MUTANT_NONATOMIC_GROUP
          enough = free_count != 0 || alloc_rd[k] == 0;
`endif
          alloc_squashed[k] = alloc_req[k] && alloc_blocked;
          alloc_is_x0[k] = alloc_req[k] && alloc_rd[k] == 0 && !alloc_is_fp[k] && !alloc_blocked;
          alloc_accepted[k] = alloc_req[k] && group_prefix && !alloc_blocked && enough;
          alloc_exhausted[k] = alloc_req[k] && group_prefix && !alloc_blocked && group_need != 0 && !enough;
`ifdef MOSAIC_RENAME_MUTANT_NO_EXHAUST_CHECK
          alloc_exhausted[k] = 1'b0;
`endif
`ifdef MOSAIC_RENAME_MUTANT_GROUP2_ONLY
          if (k >= 2) alloc_accepted[k] = 1'b0;
`endif
          alloc_new_valid[k] = alloc_accepted[k] && wants_tag[k];
`ifdef MOSAIC_RENAME_MUTANT_X0_ALLOC
          alloc_new_valid[k] = alloc_accepted[k];
`endif
          alloc_new_tag[k] = sel_found
              ? (use_mod
                  ? REN_TAG_W'(int'(sel_row) * REN_BANKS + int'(sel_bank))
                  : REN_TAG_W'((int'(sel_bank) << ROW_W) | int'(sel_row)))
              : '0;
`ifdef MOSAIC_RENAME_MUTANT_SAME_TAG_LANE1
          if (k == 1) alloc_new_tag[k] = alloc_new_tag[0];
`endif
          alloc_new_gen[k] = gen_next_c[alloc_new_tag[k]];
          alloc_old_valid[k] = alloc_new_valid[k];
          alloc_old_tag[k] = alloc_is_fp[k] ? spec_map_fp[alloc_rd[k]] : spec_map[alloc_rd[k]];
          alloc_old_gen[k] = alloc_is_fp[k] ? spec_gen_fp[alloc_rd[k]] : spec_gen[alloc_rd[k]];
          for (int unsigned j = 0; j < k; j++) begin
            if (alloc_new_valid[j] && alloc_rd[j] == alloc_rd[k] && alloc_is_fp[j] == alloc_is_fp[k]) begin
`ifndef MOSAIC_RENAME_MUTANT_WAW_OLD_FROM_MAP
              alloc_old_tag[k] = alloc_new_tag[j];
              alloc_old_gen[k] = alloc_new_gen[j];
`endif
            end
          end
        end
      end
    end
  endgenerate

  always_comb begin : elim_prep
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_zero_eff[k] = alloc_accepted[k] && !alloc_is_fp[k] && (alloc_rd[k] != 5'd0) &&
                          alloc_zero_idiom_i[k];
      alloc_mv_eff[k]   = alloc_accepted[k] && !alloc_is_fp[k] && (alloc_rd[k] != 5'd0) &&
                          !alloc_zero_idiom_i[k] && alloc_mv_en_i[k];
      mv_tag_c[k]       = spec_map[alloc_mv_src_i[5*k +: 5]];
      mv_gen_c[k]       = spec_gen[alloc_mv_src_i[5*k +: 5]];
    end
  end

  always_comb begin
    for (int unsigned s = 0; s < 3*LANES; s++) begin
      rs_tag[s] = rs_is_fp[s] ? spec_map_fp[rs_addr[s]] : spec_map[rs_addr[s]];
      rs_gen[s] = rs_is_fp[s] ? spec_gen_fp[rs_addr[s]] : spec_gen[rs_addr[s]];
      rs_bypass[s] = 1'b0;
      for (int unsigned j = 0; j < s/3; j++) begin
`ifndef MOSAIC_RENAME_MUTANT_NO_BYPASS
        if (alloc_new_valid[j] && alloc_rd[j] == rs_addr[s] && alloc_is_fp[j] == rs_is_fp[s]) begin
          rs_tag[s] = alloc_new_tag[j];
          rs_gen[s] = alloc_new_gen[j];
          rs_bypass[s] = 1'b1;
        end else if (alloc_zero_eff[j] && alloc_rd[j] == rs_addr[s] && !rs_is_fp[s]) begin
          rs_tag[s] = '0;
          rs_gen[s] = '0;
          rs_bypass[s] = 1'b0;
        end else if (alloc_mv_eff[j] && alloc_rd[j] == rs_addr[s] && !rs_is_fp[s]) begin
          rs_tag[s] = mv_tag_c[j];
          rs_gen[s] = mv_gen_c[j];
          rs_bypass[s] = 1'b0;
        end
`endif
      end
`ifdef MOSAIC_RENAME_MUTANT_NO_BYPASS_LANE3
      if (s/3 == 3) begin
        rs_bypass[s] = 1'b0;
        rs_tag[s] = rs_is_fp[s] ? spec_map_fp[rs_addr[s]] : spec_map[rs_addr[s]];
        rs_gen[s] = rs_is_fp[s] ? spec_gen_fp[rs_addr[s]] : spec_gen[rs_addr[s]];
      end
`endif
      // Integer tag 0 is permanently hardwired zero (x0 or zero-idiom alias).
      rs_is_x0[s] = !rs_is_fp[s] && ((rs_addr[s] == 5'd0) || (!rs_bypass[s] && (rs_tag[s] == '0)));
      rs_ready[s] = rs_is_x0[s] || (!rs_bypass[s] && wb_done[rs_tag[s]]);
      if (rs_is_x0[s]) begin
        rs_tag[s] = '0;
        rs_gen[s] = '0;
      end
    end
  end

`ifdef MOSAIC_RENAME_MUTANT_NO_GEN_CHECK
  assign wb_stale = wb_valid && (int'(wb_tag) >= REN_ENTRIES || !gen_valid[wb_tag] || free_bits[wb_tag]);
  assign wb1_stale = wb1_valid && (int'(wb1_tag) >= REN_ENTRIES || !gen_valid[wb1_tag] || free_bits[wb1_tag]);
  assign free_stale = free_valid && (int'(free_tag) >= REN_ENTRIES || !gen_valid[free_tag]);
`else
  assign wb_stale = wb_valid && (int'(wb_tag) >= REN_ENTRIES || !gen_valid[wb_tag] || free_bits[wb_tag] || wb_gen != gen[wb_tag]);
  assign wb1_stale = wb1_valid && (int'(wb1_tag) >= REN_ENTRIES || !gen_valid[wb1_tag] || free_bits[wb1_tag] || wb1_gen != gen[wb1_tag]);
  assign free_stale = free_valid && (int'(free_tag) >= REN_ENTRIES || !gen_valid[free_tag] || free_gen != gen[free_tag]);
`endif
`ifdef MOSAIC_RENAME_MUTANT_NO_DUP_WB_GUARD
  assign wb_duplicate = 1'b0;
  assign wb_accepted = wb_valid && !wb_stale;
  assign wb1_duplicate = 1'b0;
  assign wb1_accepted = wb1_valid && !wb1_stale && !(wb_accepted && (wb1_tag == wb_tag));
`else
  assign wb_duplicate = wb_valid && !wb_stale && wb_done[wb_tag];
  assign wb_accepted = wb_valid && !wb_stale && !wb_done[wb_tag];
  assign wb1_duplicate = wb1_valid && !wb1_stale && (wb_done[wb1_tag] || (wb_accepted && (wb1_tag == wb_tag)));
  assign wb1_accepted = wb1_valid && !wb1_stale && !wb_done[wb1_tag] && !(wb_accepted && (wb1_tag == wb_tag));
`endif
`ifdef MOSAIC_RENAME_MUTANT_NO_DOUBLE_FREE_CHECK
  assign free_double = 1'b0;
  assign free_accepted = free_valid && !free_stale;
`else
  assign free_double = free_valid && !free_stale && free_bits[free_tag];
  assign free_accepted = free_valid && !free_stale && !free_bits[free_tag];
`endif

  generate
    if (EXTRA_WB > 0) begin : g_extra_wb
      always_comb begin
        logic [EWB_N-1:0] acc_v;
        logic [REN_TAG_W-1:0] t;
        logic [REN_GEN_W-1:0] g;
        logic stale_p, dup_prior;
        acc_v         = '0;
        wbx_accepted  = '0;
        wbx_stale     = '0;
        wbx_duplicate = '0;
        t             = '0;
        g             = '0;
        stale_p       = 1'b0;
        dup_prior     = 1'b0;
        for (int unsigned p = 0; p < EXTRA_WB; p++) begin
          t = wbx_tag[p*REN_TAG_W +: REN_TAG_W];
          g = wbx_gen[p*REN_GEN_W +: REN_GEN_W];
`ifdef MOSAIC_RENAME_MUTANT_NO_GEN_CHECK
          stale_p = wbx_valid[p] && (int'(t) >= REN_ENTRIES || !gen_valid[t] || free_bits[t]);
`else
          stale_p = wbx_valid[p] && (int'(t) >= REN_ENTRIES || !gen_valid[t] || free_bits[t] || g != gen[t]);
`endif
          wbx_stale[p] = stale_p;
          dup_prior = (wb_accepted && (t == wb_tag)) || (wb1_accepted && (t == wb1_tag));
          for (int unsigned q = 0; q < p; q++) begin
            if (acc_v[q] && (t == wbx_tag[q*REN_TAG_W +: REN_TAG_W])) dup_prior = 1'b1;
          end
`ifdef MOSAIC_RENAME_MUTANT_NO_DUP_WB_GUARD
          wbx_duplicate[p] = 1'b0;
          acc_v[p]         = wbx_valid[p] && !stale_p && !dup_prior;
`else
          wbx_duplicate[p] = wbx_valid[p] && !stale_p && (wb_done[t] || dup_prior);
          acc_v[p]         = wbx_valid[p] && !stale_p && !wb_done[t] && !dup_prior;
`endif
          wbx_accepted[p]  = acc_v[p];
        end
      end
    end else begin : g_no_extra_wb
      assign wbx_accepted  = '0;
      assign wbx_stale     = '0;
      assign wbx_duplicate = '0;
    end
  endgenerate

  // Capture each release before applying its commit; never read a settled
  // post-bundle map to discover an intermediate WAW mapping. Parallel per-reg
  // update avoids chained COMMIT_LANES-deep barrel-write muxes on cmt_map_q.
  always_comb begin : commit_update
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      commit_x0_dropped[k] = commit_valid[k] && commit_rd[k] == 0 && !commit_is_fp[k];
      commit_accepted[k] = commit_valid[k] && (commit_rd[k] != 0 || commit_is_fp[k]);
      cmt_old_tag[k] = commit_is_fp[k] ? cmt_map_fp[commit_rd[k]] : cmt_map[commit_rd[k]];
      cmt_old_gen[k] = commit_is_fp[k] ? cmt_gen_fp[commit_rd[k]] : cmt_gen[commit_rd[k]];
      for (int unsigned j = 0; j < k; j++) begin
        if (commit_accepted[j] && commit_rd[j] == commit_rd[k] && commit_is_fp[j] == commit_is_fp[k]) begin
`ifdef MOSAIC_RENAME_MUTANT_WAW_COMMIT2_PRE_MAP
          if (k != 1) begin
            cmt_old_tag[k] = commit_tag[j];
            cmt_old_gen[k] = commit_gen[j];
          end
`else
          cmt_old_tag[k] = commit_tag[j];
          cmt_old_gen[k] = commit_gen[j];
`endif
        end
      end
    end
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      cmt_map_q[a] = cmt_map[a]; cmt_gen_q[a] = cmt_gen[a];
      cmt_map_fp_q[a] = cmt_map_fp[a]; cmt_gen_fp_q[a] = cmt_gen_fp[a];
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (commit_accepted[k] && (commit_rd[k] == 5'(a))) begin
          if (commit_is_fp[k]) begin
            cmt_map_fp_q[a] = commit_tag[k]; cmt_gen_fp_q[a] = commit_gen[k];
          end else begin
            cmt_map_q[a] = commit_tag[k]; cmt_gen_q[a] = commit_gen[k];
          end
        end
      end
    end
    // Refcount-free, leak-free alias guard: release cmt_old_tag[k] iff no
    // committed integer register still maps to it after this commit bundle.
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      logic still_aliased_v;
      still_aliased_v = 1'b0;
      if (commit_accepted[k] && !commit_is_fp[k] && (cmt_old_tag[k] != '0)) begin
        for (int unsigned a = 1; a < REN_ARCH_REGS; a++) begin
          if (cmt_map_q[a] == cmt_old_tag[k]) still_aliased_v = 1'b1;
        end
      end
      commit_supersedes[k] = commit_accepted[k] && cmt_old_tag[k] != 0 &&
          (cmt_old_tag[k] != commit_tag[k] || cmt_old_gen[k] != commit_gen[k]) &&
          !still_aliased_v;
    end
    cmt_owned_q = cmt_owned;
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      if (commit_supersedes[k] && int'(cmt_old_tag[k]) < REN_ENTRIES) begin
        cmt_owned_q[cmt_old_tag[k]] = 1'b0;
      end
      if (commit_accepted[k] && int'(commit_tag[k]) < REN_ENTRIES) begin
        cmt_owned_q[commit_tag[k]] = 1'b1;
      end
    end
    cmt_owned_q[0] = 1'b1;
  end
  always_comb begin
    spec_eq_cmt = 1'b1;
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      if (spec_map[a] != cmt_map[a] || spec_gen[a] != cmt_gen[a] ||
          spec_map_fp[a] != cmt_map_fp[a] || spec_gen_fp[a] != cmt_gen_fp[a]) spec_eq_cmt = 1'b0;
    end
  end
  assign ckpt_committed = spec_eq_cmt;
  assign squash_underflow = squash && !ckpt_seen;
`ifdef MOSAIC_RENAME_MUTANT_NO_BOUNDARY_CHECK
  assign squash_not_committed = 1'b0;
  assign squash_accepted = squash && ckpt_seen;
`else
  assign squash_not_committed = squash && ckpt_seen && !ckpt_at_boundary;
  assign squash_accepted = squash && ckpt_seen && ckpt_at_boundary;
`endif
  assign journal_overflow = j_overflow;

  always_comb begin : masks
    logic [REN_ENTRIES-1:0] alloc_mask_all, alloc_mask_lane;
    logic [REN_ENTRIES-1:0] wb_set_mask;
`ifndef MOSAIC_RENAME_MUTANT_NO_FREE_RESTORE
    logic [REN_ENTRIES-1:0] same_cycle_ret_c;
`endif
    same_cycle_free_c = '0;
    if (free_accepted) same_cycle_free_c = same_cycle_free_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << free_tag);
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      if (commit_supersedes[k]) begin
        same_cycle_free_c = same_cycle_free_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << cmt_old_tag[k]);
      end
    end

    begin : b_alloc_mask
      logic [REN_ENTRIES-1:0] atree [0:LANE_P2-1];
      logic [REN_ENTRIES-1:0] pfx_mask;
      logic [LANE_P2-1:0] av_v;
      logic [REN_TAG_W-1:0] av_tag [0:LANE_P2-1];
      for (int unsigned i = 0; i < LANE_P2; i++) begin
        atree[i]  = '0;
        av_v[i]   = 1'b0;
        av_tag[i] = '0;
      end
      pfx_mask = '0;
      for (int unsigned k = 0; k < LANES; k++) begin
        alloc_mask_lane = alloc_new_valid[k]
            ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << alloc_new_tag[k])
            : '0;
        atree[k]  = alloc_mask_lane;
        av_v[k]   = alloc_new_valid[k];
        av_tag[k] = alloc_new_tag[k];
        if (NUM_BR_CKPT > 0) begin : g_pf_ckpt
          pfx_mask       = pfx_mask | alloc_mask_lane;
          post_free_c[k] = (free_bits & ~pfx_mask) | same_cycle_free_c;
        end else begin : g_pf_none
          post_free_c[k] = '0;
        end
      end
      for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
        for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
          atree[i]  = atree[2*i] | atree[2*i + 1];
          av_tag[i] = av_v[2*i + 1] ? av_tag[2*i + 1] : av_tag[2*i];
          av_v[i]   = av_v[2*i + 1] | av_v[2*i];
        end
      end
      alloc_mask_all = atree[0];
      alloc_ptr_q    = av_v[0] ? next_tag(av_tag[0]) : alloc_ptr;
    end

    free_q = (free_bits & ~alloc_mask_all) | same_cycle_free_c;
    genv_q = gen_valid | alloc_mask_all;
    wbd_q  = wb_done & ~alloc_mask_all;
    for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
      gen_q[t] = gen[t];
      for (int unsigned k = 0; k < LANES; k++) begin
        if (alloc_new_valid[k] && alloc_new_tag[k] == REN_TAG_W'(t)) begin
          gen_q[t] = alloc_new_gen[k];
        end
      end
`else
      gen_q[t] = alloc_mask_all[t] ? gen_next_c[t] : gen[t];
`endif
    end

`ifndef MOSAIC_RENAME_MUTANT_NO_FREE_RESTORE
    // O(1) per-tag undo-snapshot restore on committed-boundary squash:
    // completely eliminates the REN_ROB-stage combinational journal-unwind loop.
    // Any tag allocated in the live window returns to its pre-window snapshot
    // unless a same-edge commit permanently retains that (tag, gen) identity.
    for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
      same_cycle_ret_c[t] = 1'b0;
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (commit_accepted[k] && commit_tag[k] == REN_TAG_W'(t) &&
            commit_gen[k] == gen[t]) begin
          same_cycle_ret_c[t] = 1'b1;
        end
      end
      if (squash_accepted && u_live[t] && !same_cycle_ret_c[t]) begin
        free_q[t] = 1'b1;
        gen_q[t]  = u_prev_valid[t] ? u_prev_gen[t] : '0;
        genv_q[t] = u_prev_valid[t];
        wbd_q[t]  = u_prev_wb[t];
      end
    end
`endif

    // Wave 11A: 1-cycle O(1) checkpointed free-list restore on branch mispredict.
    if (br_rec_eff) begin
`ifdef MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE
      free_q = rec_free_no_since_c | same_cycle_free_c;
`else
      free_q = rec_free_bits_c | same_cycle_free_c;
`endif
    end

    wb_set_mask = '0;
    if (wb_accepted)  wb_set_mask = wb_set_mask | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb_tag);
    if (wb1_accepted) wb_set_mask = wb_set_mask | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb1_tag);
    if (EXTRA_WB > 0) begin : g_wbd_extra
      for (int p = 0; p < int'(EXTRA_WB); p++) begin
        if (wbx_accepted[p]) begin
          wb_set_mask = wb_set_mask | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wbx_tag[p*REN_TAG_W +: REN_TAG_W]);
        end
      end
    end
    wbd_q = wbd_q | wb_set_mask;

`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_FREE
    // O(1) committed arch-RAT free-list restore on full pipeline flush.
    if (flush_restore) begin
      free_q = ~cmt_owned_q;
    end
`endif
  end
  always_comb begin : spec_map_update
    localparam int unsigned LP2 = (LANES <= 1) ? 1 : ((LANES <= 2) ? 2 : ((LANES <= 4) ? 4 : ((LANES <= 8) ? 8 : 16)));
    localparam int unsigned LLOG = (LP2 <= 1) ? 0 : $clog2(LP2);
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      logic [REN_TAG_W-1:0] base_i, base_f;
      logic [REN_GEN_W-1:0] base_gi, base_gf;
      logic [LP2-1:0] hit_i, hit_f;
      logic [MAP_W-1:0] ti [0:LP2-1], tf [0:LP2-1];
      base_i  = spec_map[a];    base_gi = spec_gen[a];
      base_f  = spec_map_fp[a]; base_gf = spec_gen_fp[a];
      if (br_rec_eff) begin
        base_i  = rec_spec_map_c[a];    base_gi = rec_spec_gen_c[a];
        base_f  = rec_spec_map_fp_c[a]; base_gf = rec_spec_gen_fp_c[a];
      end
      if (squash_accepted) begin
        base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
        base_f  = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
      end
`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_SPEC
      if (flush_restore) begin
        base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
        base_f  = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
      end
`endif
      // Balanced binary priority-mux tree (youngest/highest lane wins): O(log LANES).
      hit_i = '0;
      hit_f = '0;
      for (int unsigned k = 0; k < LP2; k++) begin
        ti[k] = '0;
        tf[k] = '0;
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        logic rd_eq_i, rd_eq_f;
        logic [REN_TAG_W-1:0] new_t_i;
        logic [REN_GEN_W-1:0] new_g_i;
        rd_eq_i = (alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k]) &&
                  (alloc_rd[k] == 5'(a)) && !alloc_is_fp[k];
        rd_eq_f = alloc_new_valid[k] && (alloc_rd[k] == 5'(a)) && alloc_is_fp[k];
        new_t_i = alloc_zero_eff[k] ? {REN_TAG_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_tag_c[k] : alloc_new_tag[k]);
        new_g_i = alloc_zero_eff[k] ? {REN_GEN_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_gen_c[k] : alloc_new_gen[k]);
        hit_i[k] = rd_eq_i;
        hit_f[k] = rd_eq_f;
        ti[k]    = {new_g_i, new_t_i};
        tf[k]    = {alloc_new_gen[k], alloc_new_tag[k]};
      end
      for (int lvl = 0; lvl < int'(LLOG); lvl++) begin
        for (int unsigned i = 0; i < (LP2 >> (lvl + 1)); i++) begin
          ti[i]    = hit_i[2*i + 1] ? ti[2*i + 1] : ti[2*i];
          hit_i[i] = hit_i[2*i + 1] | hit_i[2*i];
          tf[i]    = hit_f[2*i + 1] ? tf[2*i + 1] : tf[2*i];
          hit_f[i] = hit_f[2*i + 1] | hit_f[2*i];
        end
      end
      {spec_gen_q[a],    spec_map_q[a]}    = hit_i[0] ? ti[0] : {base_gi, base_i};
      {spec_gen_fp_q[a], spec_map_fp_q[a]} = hit_f[0] ? tf[0] : {base_gf, base_f};

      // Per-lane post-allocation snapshots (used only when NUM_BR_CKPT > 0).
      if (NUM_BR_CKPT > 0) begin : g_post_snap
        logic [REN_TAG_W-1:0] m_i, m_f;
        logic [REN_GEN_W-1:0] g_i, g_f;
        m_i = base_i; g_i = base_gi;
        m_f = base_f; g_f = base_gf;
        for (int unsigned k = 0; k < LANES; k++) begin
          if ((alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k]) &&
              (alloc_rd[k] == 5'(a))) begin
            if (alloc_is_fp[k]) begin
              m_f = alloc_new_tag[k]; g_f = alloc_new_gen[k];
            end else begin
              m_i = alloc_zero_eff[k] ? {REN_TAG_W{1'b0}}
                  : (alloc_mv_eff[k]  ? mv_tag_c[k] : alloc_new_tag[k]);
              g_i = alloc_zero_eff[k] ? {REN_GEN_W{1'b0}}
                  : (alloc_mv_eff[k]  ? mv_gen_c[k] : alloc_new_gen[k]);
            end
          end
          post_map_c[k][a]    = m_i; post_gen_c[k][a]    = g_i;
          post_map_fp_c[k][a] = m_f; post_gen_fp_c[k][a] = g_f;
        end
      end else begin : g_no_post_snap
        for (int unsigned k = 0; k < LANES; k++) begin
          post_map_c[k][a]    = '0; post_gen_c[k][a]    = '0;
          post_map_fp_c[k][a] = '0; post_gen_fp_c[k][a] = '0;
        end
      end
    end
  end

  always_comb begin : journal
    logic [JIDX_W-1:0] tail;
    logic [JSEQ_W-1:0] seq_v;
    logic [REN_TAG_W-1:0] head_tag_c [0:COMMIT_LANES-1];
    logic [REN_GEN_W-1:0] head_gen_c [0:COMMIT_LANES-1];
    logic [COMMIT_LANES-1:0] pop_valid_c;
    logic [REN_ENTRIES-1:0] j_push_mask_c;
    int unsigned pop_cnt;
    for (int unsigned d = 0; d < COMMIT_LANES; d++) begin
      logic [JIDX_W-1:0] ridx;
      ridx = journal_index(int'(j_head) + d);
      head_tag_c[d] = j_tag[ridx];
      head_gen_c[d] = j_gen[ridx];
    end
    j_head_q     = j_empty_now ? '0 : j_head;
    j_len_q      = j_empty_now ? '0 : j_len;
    j_head_seq_q = j_empty_now ? '0 : j_head_seq;
    j_overflow_q = j_overflow;
    pop_valid_c  = '0;
    pop_cnt      = 0;
`ifndef MOSAIC_RENAME_MUTANT_JOURNAL_NO_RETIRE_FREE
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      logic [POP_IDX_W-1:0] pidx;
      pidx = POP_IDX_W'(pop_cnt);
      if (!j_empty_now && commit_accepted[k] && (int'(j_len) > pop_cnt) &&
          head_tag_c[pidx] == commit_tag[k] && head_gen_c[pidx] == commit_gen[k]) begin
        pop_valid_c[k] = 1'b1;
        pop_cnt        = pop_cnt + 1;
      end
    end
    if (!j_empty_now && pop_cnt != 0) begin
      j_head_q     = journal_index(int'(j_head) + pop_cnt);
      j_len_q      = j_len - REN_JLEN_W'(pop_cnt);
      j_head_seq_q = j_head_seq + JSEQ_W'(pop_cnt);
    end
`endif
    if (br_rec_eff) begin
      j_len_q = j_len_q - rec_squash_cnt_c;
    end
    j_tail_pre_alloc_c = j_head_seq_q + JSEQ_W'(j_len_q);
    seq_v = j_tail_pre_alloc_c;
    tail = journal_index(int'(j_head_q) + int'(j_len_q));
    begin : b_jpush_mask
      logic [REN_ENTRIES-1:0] jtree [0:LANE_P2-1];
      logic [REN_JLEN_W-1:0] rem_cap_c, total_push_c;
      logic [15:0] push_bits_c;
      logic [LANES-1:0] ovf_bits_c;
      for (int unsigned i = 0; i < LANE_P2; i++) jtree[i] = '0;
      rem_cap_c   = REN_JLEN_W'(REN_ROB) - j_len_q;
      push_bits_c = 16'd0;
      ovf_bits_c  = '0;
      for (int unsigned k = 0; k < LANES; k++) begin
        logic [15:0] older_av_c;
        logic [3:0] pfx_k, pfx_incl_k;
        logic can_push_k;
        older_av_c = 16'd0;
        for (int unsigned j = 0; j < k; j++) older_av_c[j] = alloc_new_valid[j];
        pfx_k      = popcnt16_sat(older_av_c);
        can_push_k = alloc_new_valid[k] && (REN_JLEN_W'(pfx_k) < rem_cap_c);
`ifdef MOSAIC_RENAME_MUTANT_CKPT_ALLOC_LEAK
        can_push_k = can_push_k && !ckpt_valid;
`endif
        j_push[k]      = can_push_k;
        j_idx[k]       = journal_index(int'(tail) + int'(pfx_k));
        push_bits_c[k] = can_push_k;
        ovf_bits_c[k]  = alloc_new_valid[k] && !can_push_k;
        jtree[k]       = can_push_k ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << alloc_new_tag[k]) : '0;
        pfx_incl_k     = popcnt16_sat(push_bits_c);
        post_j_seq_c[k] = seq_v + JSEQ_W'(pfx_incl_k);
      end
      total_push_c = REN_JLEN_W'(popcnt16_sat(push_bits_c));
      j_len_q      = j_len_q + total_push_c;
      if (|ovf_bits_c) j_overflow_q = 1'b1;
      for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
        for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
          jtree[i] = jtree[2*i] | jtree[2*i + 1];
        end
      end
      j_push_mask_c = jtree[0];
    end
    if (j_empty_now || j_len_q == 0) j_overflow_q = 1'b0;

    // Update O(1) per-tag undo-window membership & first-touch capture mask.
    u_live_base = j_empty_now ? '0 : u_live;
    for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (pop_valid_c[k] && commit_tag[k] == REN_TAG_W'(t) && commit_gen[k] == gen[t]) begin
          u_live_base[t] = 1'b0;
        end
      end
    end
    u_cap_mask_c = j_push_mask_c & ~u_live_base;
    u_live_q     = (br_rec_eff ? (u_live_base & ~rec_free_bits_c) : u_live_base) | j_push_mask_c;
  end

  generate
    if (NUM_BR_CKPT > 0) begin : g_br_ckpt
      logic [REN_TAG_W-1:0]   ckpt_spec_map [CKPT_N][REN_ARCH_REGS];
      logic [REN_GEN_W-1:0]   ckpt_spec_gen [CKPT_N][REN_ARCH_REGS];
      logic [REN_TAG_W-1:0]   ckpt_spec_map_fp [CKPT_N][REN_ARCH_REGS];
      logic [REN_GEN_W-1:0]   ckpt_spec_gen_fp [CKPT_N][REN_ARCH_REGS];
      logic [JSEQ_W-1:0]      ckpt_j_seq [CKPT_N];
      logic [REN_ENTRIES-1:0] ckpt_free_bits [CKPT_N];
      logic [REN_ENTRIES-1:0] ckpt_freed_since [CKPT_N];
      logic [JSEQ_W-1:0]      rec_diff_c;

      // Checkpoint payload storage intentionally unreset (SRAM/BRAM-friendly).
      // ckpt_freed_since[c] accumulates tags freed by older commits after
      // checkpoint c was captured, and is zeroed on capture (same-cycle frees
      // are already baked into post_free_c[k]).
      always_ff @(posedge clk) begin
        for (int unsigned c = 0; c < CKPT_N; c++) begin
          ckpt_freed_since[c] <= ckpt_freed_since[c] | same_cycle_free_c;
        end
        for (int unsigned k = 0; k < LANES; k++) begin
          if (br_ckpt_take_i[k] && alloc_accepted[k] && !alloc_blocked) begin
            logic [CKPT_ID_W-1:0] cid_v;
            cid_v = br_ckpt_id_i[k*CKPT_ID_W +: CKPT_ID_W];
            for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
              ckpt_spec_map[cid_v][a]    <= post_map_c[k][a];
              ckpt_spec_gen[cid_v][a]    <= post_gen_c[k][a];
              ckpt_spec_map_fp[cid_v][a] <= post_map_fp_c[k][a];
              ckpt_spec_gen_fp[cid_v][a] <= post_gen_fp_c[k][a];
            end
            ckpt_j_seq[cid_v]       <= post_j_seq_c[k];
            ckpt_free_bits[cid_v]   <= post_free_c[k];
            ckpt_freed_since[cid_v] <= '0;
          end
        end
      end

      always_ff @(posedge clk) begin
        if (rst) j_head_seq <= '0;
        else     j_head_seq <= j_head_seq_q;
      end

      assign rec_diff_c = (j_head_seq + JSEQ_W'(j_len)) - ckpt_j_seq[br_rec_id_i];
      assign rec_squash_cnt_c = (rec_diff_c <= JSEQ_W'(j_len)) ? REN_JLEN_W'(rec_diff_c) : j_len;
      assign rec_free_bits_c     = ckpt_free_bits[br_rec_id_i] | ckpt_freed_since[br_rec_id_i];
      assign rec_free_no_since_c = ckpt_free_bits[br_rec_id_i];
      for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rec_map
        assign rec_spec_map_c[a]    = ckpt_spec_map[br_rec_id_i][a];
        assign rec_spec_gen_c[a]    = ckpt_spec_gen[br_rec_id_i][a];
        assign rec_spec_map_fp_c[a] = ckpt_spec_map_fp[br_rec_id_i][a];
        assign rec_spec_gen_fp_c[a] = ckpt_spec_gen_fp[br_rec_id_i][a];
      end
    end else begin : g_no_br_ckpt
      assign j_head_seq = '0;
      assign rec_squash_cnt_c = '0;
      assign rec_free_bits_c     = '0;
      assign rec_free_no_since_c = '0;
      for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rec_zero
        assign rec_spec_map_c[a]    = '0;
        assign rec_spec_gen_c[a]    = '0;
        assign rec_spec_map_fp_c[a] = '0;
        assign rec_spec_gen_fp_c[a] = '0;
      end
    end
  endgenerate

  // Bulk payload arrays (gen, u_prev_gen, j_tag, j_gen) are intentionally
  // unreset (SRAM/RF-friendly) and always gated by reset-clean valid vectors.
  always_ff @(posedge clk) begin
    if (!rst) begin
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        gen[t] <= gen_q[t];
        if (u_cap_mask_c[t]) begin
          u_prev_gen[t] <= gen_valid[t] ? gen[t] : '0;
        end
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        if (j_push[k]) begin
          j_tag[j_idx[k]] <= alloc_new_tag[k];
          j_gen[j_idx[k]] <= alloc_new_gen[k];
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        spec_map[a] <= REN_TAG_W'(a); cmt_map[a] <= REN_TAG_W'(a);
        spec_gen[a] <= '0; cmt_gen[a] <= '0;
        spec_map_fp[a] <= '0; cmt_map_fp[a] <= '0;
        spec_gen_fp[a] <= '0; cmt_gen_fp[a] <= '0;
      end
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        free_bits[t] <= t >= REN_ARCH_REGS;
        cmt_owned[t] <= t < REN_ARCH_REGS;
      end
      gen_valid <= '0; wb_done <= '0;
      u_live <= '0; u_prev_valid <= '0; u_prev_wb <= '0;
      alloc_ptr <= REN_TAG_W'(REN_ARCH_REGS);
      j_head <= '0; j_len <= '0; j_overflow <= 1'b0;
      ckpt_seen <= 1'b0; ckpt_at_boundary <= 1'b0;
    end else begin
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        spec_map[a] <= spec_map_q[a]; spec_gen[a] <= spec_gen_q[a];
        cmt_map[a] <= cmt_map_q[a]; cmt_gen[a] <= cmt_gen_q[a];
        spec_map_fp[a] <= spec_map_fp_q[a]; spec_gen_fp[a] <= spec_gen_fp_q[a];
        cmt_map_fp[a] <= cmt_map_fp_q[a]; cmt_gen_fp[a] <= cmt_gen_fp_q[a];
      end
      free_bits <= free_q; cmt_owned <= cmt_owned_q; gen_valid <= genv_q; wb_done <= wbd_q;
      u_live <= u_live_q;
      u_prev_valid <= (u_prev_valid & ~u_cap_mask_c) | (gen_valid & u_cap_mask_c);
      u_prev_wb    <= (u_prev_wb    & ~u_cap_mask_c) | (wb_done   & u_cap_mask_c);
      alloc_ptr <= alloc_ptr_q;
      j_head <= j_head_q; j_len <= j_len_q; j_overflow <= j_overflow_q;
      if (flush_restore) begin ckpt_seen <= 1'b1; ckpt_at_boundary <= 1'b1; end
      else if (ckpt_valid && !squash) begin ckpt_seen <= 1'b1; ckpt_at_boundary <= spec_eq_cmt; end
    end
  end
  assign dbg_free_mask = free_bits;
  assign dbg_gen_valid = gen_valid;
  assign dbg_wb_done = wb_done;
  assign dbg_j_len = j_len;
  for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_dbg_gen
    assign dbg_tag_gen[t*REN_GEN_W +: REN_GEN_W] = gen[t];
  end
  for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_dbg_map
    assign dbg_spec_map[a*MAP_W +: MAP_W] = {spec_gen[a], spec_map[a]};
    assign dbg_cmt_map[a*MAP_W +: MAP_W] = {cmt_gen[a], cmt_map[a]};
    assign dbg_spec_map_fp[a*MAP_W +: MAP_W] = {spec_gen_fp[a], spec_map_fp[a]};
    assign dbg_cmt_map_fp[a*MAP_W +: MAP_W] = {cmt_gen_fp[a], cmt_map_fp[a]};
  end
endmodule : mosaic_rename
`resetall
`default_nettype wire
