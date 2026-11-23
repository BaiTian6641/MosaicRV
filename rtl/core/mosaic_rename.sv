// Register rename: independent allocation/commit widths, oldest-first lanes.
// Integer and FP maps share the physical free pool; f0 is not integer x0.
// Groups preflight both physical tags and undo slots before any lane changes.
// Sources see the youngest OLDER same-namespace producer (j < lane), not-ready.
// WAW old mappings and commit releases follow the preceding OLDER prefix.
// Checkpoints sample the pre-edge committed boundary; same-edge allocations are
// younger and journalled. Squash reverses the live journal exactly; full flush
// retains post-commit maps and allocation generations, rejecting stale results.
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
    parameter int unsigned COMMIT_LANES = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH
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
  generate
    if (LANES < 1 || LANES > 4 || COMMIT_LANES < 1 || COMMIT_LANES > 4) begin : g_bad_lanes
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
  logic [REN_GEN_W-1:0] gen [REN_ENTRIES], gen_q [REN_ENTRIES];
  logic [REN_TAG_W-1:0] alloc_ptr, alloc_ptr_q;
  logic [REN_TAG_W-1:0] j_tag [REN_ROB];
  logic [REN_GEN_W-1:0] j_gen [REN_ROB];
  logic j_prev_valid [REN_ROB], j_prev_wb [REN_ROB];
  logic [JIDX_W-1:0] j_head, j_head_q;
  logic [REN_JLEN_W-1:0] j_len, j_len_q;
  logic ckpt_seen, ckpt_at_boundary, j_overflow, j_overflow_q;
  logic j_push [0:LANES-1];
  logic [JIDX_W-1:0] j_idx [0:LANES-1];
  logic j_empty_now, spec_eq_cmt;
  logic [REN_ENTRIES-1:0] bias_bank_mask [0:LANES-1];
  logic wants_tag [0:LANES-1];
  logic group_prefix, group_enough, alloc_blocked;
  int unsigned group_need;
  logic [REN_TAG_W-1:0] cmt_old_tag [0:COMMIT_LANES-1];
  logic [REN_GEN_W-1:0] cmt_old_gen [0:COMMIT_LANES-1];
  logic commit_supersedes [0:COMMIT_LANES-1];

  function automatic logic [REN_TAG_W-1:0] next_tag(input logic [REN_TAG_W-1:0] tag);
    return tag == REN_TAG_W'(REN_ENTRIES-1) ? '0 : tag + REN_TAG_W'(1);
  endfunction
  function automatic logic [JIDX_W-1:0] journal_index(input int unsigned index);
    return JIDX_W'(index >= REN_ROB ? index - REN_ROB : index);
  endfunction
  function automatic logic [REN_TAG_W-1:0] scan_free(
      input logic [REN_ENTRIES-1:0] mask, input logic [REN_TAG_W-1:0] ptr);
    logic seen;
    int unsigned index;
    seen = 1'b0;
    scan_free = '0;
    for (int unsigned i = 0; i < REN_ENTRIES; i++) begin
      index = int'(ptr) + i;
      if (index >= REN_ENTRIES) index = index - REN_ENTRIES;
      if (!seen && mask[index]) begin
        scan_free = REN_TAG_W'(index);
        seen = 1'b1;
      end
    end
  endfunction
  function automatic logic [REN_TAG_W:0] count_free(input logic [REN_ENTRIES-1:0] mask);
    count_free = '0;
    for (int unsigned t = 0; t < REN_ENTRIES; t++) count_free += (REN_TAG_W+1)'(mask[t]);
  endfunction

  assign free_count = count_free(free_bits);
  assign j_empty_now = (ckpt_valid && !squash) || flush_restore || squash_accepted;
  // Conservative: same-cycle retire slots/tags are not used by allocation.
  assign journal_free_count = j_empty_now ? REN_JLEN_W'(REN_ROB) : REN_JLEN_W'(REN_ROB) - j_len;
  assign alloc_blocked = squash || flush_restore;
  always_comb begin
    group_need = 0;
    group_prefix = 1'b1;
    for (int unsigned k = 0; k < LANES; k++) begin
      wants_tag[k] = alloc_req[k] && (alloc_is_fp[k] || alloc_rd[k] != 0);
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
    // target different clusters is biased to two different banks. A single
    // group-wide mask applied lane 0's bank to every lane and mis-biased the
    // younger lanes' destinations whenever the lanes' affinities differed.
    for (int unsigned k = 0; k < LANES; k++) begin
      bias_bank_mask[k] = '0;
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        if ((t >> ROW_W) == int'(alloc_bias_bank[k])) bias_bank_mask[k][t] = 1'b1;
      end
    end
  end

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
      alloc_new_gen[k] = gen_valid[alloc_new_tag[k]] ? gen[alloc_new_tag[k]] + REN_GEN_W'(1) : '0;
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
      if (k == 0) alloc_new_gen[k] = gen_valid[unbiased] ? gen[unbiased] + REN_GEN_W'(1) : '0;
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

  always_comb begin
    for (int unsigned s = 0; s < 3*LANES; s++) begin
      rs_is_x0[s] = rs_addr[s] == 0 && !rs_is_fp[s];
      rs_tag[s] = rs_is_fp[s] ? spec_map_fp[rs_addr[s]] : spec_map[rs_addr[s]];
      rs_gen[s] = rs_is_fp[s] ? spec_gen_fp[rs_addr[s]] : spec_gen[rs_addr[s]];
      rs_bypass[s] = 1'b0;
      for (int unsigned j = 0; j < s/3; j++) begin
`ifndef MOSAIC_RENAME_MUTANT_NO_BYPASS
        if (alloc_new_valid[j] && alloc_rd[j] == rs_addr[s] && alloc_is_fp[j] == rs_is_fp[s]) begin
          rs_tag[s] = alloc_new_tag[j];
          rs_gen[s] = alloc_new_gen[j];
          rs_bypass[s] = 1'b1;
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

  // Capture each release before applying its commit; never read a settled
  // post-bundle map to discover an intermediate WAW mapping.
  always_comb begin
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      cmt_map_q[a] = cmt_map[a]; cmt_gen_q[a] = cmt_gen[a];
      cmt_map_fp_q[a] = cmt_map_fp[a]; cmt_gen_fp_q[a] = cmt_gen_fp[a];
    end
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      commit_x0_dropped[k] = commit_valid[k] && commit_rd[k] == 0 && !commit_is_fp[k];
      commit_accepted[k] = commit_valid[k] && (commit_rd[k] != 0 || commit_is_fp[k]);
      cmt_old_tag[k] = commit_is_fp[k] ? cmt_map_fp_q[commit_rd[k]] : cmt_map_q[commit_rd[k]];
      cmt_old_gen[k] = commit_is_fp[k] ? cmt_gen_fp_q[commit_rd[k]] : cmt_gen_q[commit_rd[k]];
`ifdef MOSAIC_RENAME_MUTANT_WAW_COMMIT2_PRE_MAP
      if (k == 1) begin
        cmt_old_tag[k] = commit_is_fp[k] ? cmt_map_fp[commit_rd[k]] : cmt_map[commit_rd[k]];
        cmt_old_gen[k] = commit_is_fp[k] ? cmt_gen_fp[commit_rd[k]] : cmt_gen[commit_rd[k]];
      end
`endif
      commit_supersedes[k] = commit_accepted[k] && cmt_old_tag[k] != 0 &&
          (cmt_old_tag[k] != commit_tag[k] || cmt_old_gen[k] != commit_gen[k]);
      if (commit_accepted[k]) begin
        if (commit_is_fp[k]) begin
          cmt_map_fp_q[commit_rd[k]] = commit_tag[k]; cmt_gen_fp_q[commit_rd[k]] = commit_gen[k];
        end else begin
          cmt_map_q[commit_rd[k]] = commit_tag[k]; cmt_gen_q[commit_rd[k]] = commit_gen[k];
        end
      end
    end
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
`ifndef MOSAIC_RENAME_MUTANT_NO_FREE_RESTORE
    logic [JIDX_W-1:0] index;
    logic retained;
`endif
    free_q = free_bits; genv_q = gen_valid; wbd_q = wb_done;
    for (int unsigned t = 0; t < REN_ENTRIES; t++) gen_q[t] = gen[t];
    alloc_ptr_q = alloc_ptr;
    for (int unsigned k = 0; k < LANES; k++) begin
      if (alloc_new_valid[k]) begin
        free_q[alloc_new_tag[k]] = 1'b0;
        gen_q[alloc_new_tag[k]] = alloc_new_gen[k];
        genv_q[alloc_new_tag[k]] = 1'b1;
        wbd_q[alloc_new_tag[k]] = 1'b0;
        alloc_ptr_q = next_tag(alloc_new_tag[k]);
      end
    end
    if (free_accepted) free_q[free_tag] = 1'b1;
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      if (commit_supersedes[k]) free_q[cmt_old_tag[k]] = 1'b1;
    end
`ifndef MOSAIC_RENAME_MUTANT_NO_FREE_RESTORE
    index = '0;
    retained = 1'b0;
    // Reverse program order is essential if one tag was freed/reused within
    // the window: every inverse applies to the preceding inverse's result.
    for (int unsigned n = 0; n < REN_ROB; n++) begin
      if (squash_accepted && n < int'(j_len)) begin
        index = journal_index(int'(j_head) + int'(j_len) - 1 - n);
        // Commits are permanent, including a commit on the redirect edge.
        retained = 1'b0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          if (commit_accepted[k] && commit_tag[k] == j_tag[index] &&
              commit_gen[k] == j_gen[index]) retained = 1'b1;
        end
        if (!retained) begin
          free_q[j_tag[index]] = 1'b1;
          gen_q[j_tag[index]] = j_prev_valid[index] ? gen_q[j_tag[index]] - REN_GEN_W'(1) : '0;
          genv_q[j_tag[index]] = j_prev_valid[index];
          wbd_q[j_tag[index]] = j_prev_wb[index];
        end
      end
    end
`endif
    if (wb_accepted) wbd_q[wb_tag] = 1'b1;
    if (wb1_accepted) wbd_q[wb1_tag] = 1'b1;
`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_FREE
    if (flush_restore) begin
      free_q = '1;
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        free_q[cmt_map_q[a]] = 1'b0;
        free_q[cmt_map_fp_q[a]] = 1'b0;
      end
    end
`endif
  end
  always_comb begin
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      spec_map_q[a] = spec_map[a]; spec_gen_q[a] = spec_gen[a];
      spec_map_fp_q[a] = spec_map_fp[a]; spec_gen_fp_q[a] = spec_gen_fp[a];
      if (squash_accepted) begin
        spec_map_q[a] = cmt_map_q[a]; spec_gen_q[a] = cmt_gen_q[a];
        spec_map_fp_q[a] = cmt_map_fp_q[a]; spec_gen_fp_q[a] = cmt_gen_fp_q[a];
      end
`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_SPEC
      if (flush_restore) begin
        spec_map_q[a] = cmt_map_q[a]; spec_gen_q[a] = cmt_gen_q[a];
        spec_map_fp_q[a] = cmt_map_fp_q[a]; spec_gen_fp_q[a] = cmt_gen_fp_q[a];
      end
`endif
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      if (alloc_new_valid[k]) begin
        if (alloc_is_fp[k]) begin
          spec_map_fp_q[alloc_rd[k]] = alloc_new_tag[k]; spec_gen_fp_q[alloc_rd[k]] = alloc_new_gen[k];
        end else begin
          spec_map_q[alloc_rd[k]] = alloc_new_tag[k]; spec_gen_q[alloc_rd[k]] = alloc_new_gen[k];
        end
      end
    end
  end

  always_comb begin : journal
    logic [JIDX_W-1:0] tail;
    j_head_q = j_empty_now ? '0 : j_head;
    j_len_q = j_empty_now ? '0 : j_len;
    j_overflow_q = j_overflow;
`ifndef MOSAIC_RENAME_MUTANT_JOURNAL_NO_RETIRE_FREE
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      if (!j_empty_now && commit_accepted[k] && j_len_q != 0 &&
          j_tag[j_head_q] == commit_tag[k] && j_gen[j_head_q] == commit_gen[k]) begin
        j_head_q = journal_index(int'(j_head_q) + 1);
        j_len_q = j_len_q - REN_JLEN_W'(1);
      end
    end
`endif
    tail = journal_index(int'(j_head_q) + int'(j_len_q));
    for (int unsigned k = 0; k < LANES; k++) begin
      j_idx[k] = tail;
      j_push[k] = alloc_new_valid[k] && int'(j_len_q) < REN_ROB;
`ifdef MOSAIC_RENAME_MUTANT_CKPT_ALLOC_LEAK
      j_push[k] = j_push[k] && !ckpt_valid;
`endif
      if (j_push[k]) begin
        tail = journal_index(int'(tail) + 1);
        j_len_q = j_len_q + REN_JLEN_W'(1);
      end else if (alloc_new_valid[k]) j_overflow_q = 1'b1;
    end
    if (j_empty_now || j_len_q == 0) j_overflow_q = 1'b0;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        spec_map[a] <= REN_TAG_W'(a); cmt_map[a] <= REN_TAG_W'(a);
        spec_gen[a] <= '0; cmt_gen[a] <= '0;
        spec_map_fp[a] <= '0; cmt_map_fp[a] <= '0;
        spec_gen_fp[a] <= '0; cmt_gen_fp[a] <= '0;
      end
      for (int unsigned t = 0; t < REN_ENTRIES; t++) free_bits[t] <= t >= REN_ARCH_REGS;
      gen_valid <= '0; wb_done <= '0;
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
      free_bits <= free_q; gen_valid <= genv_q; wb_done <= wbd_q;
      for (int unsigned t = 0; t < REN_ENTRIES; t++) gen[t] <= gen_q[t];
      alloc_ptr <= alloc_ptr_q;
      for (int unsigned k = 0; k < LANES; k++) begin
        if (j_push[k]) begin
          j_tag[j_idx[k]] <= alloc_new_tag[k]; j_gen[j_idx[k]] <= alloc_new_gen[k];
          j_prev_valid[j_idx[k]] <= gen_valid[alloc_new_tag[k]];
          j_prev_wb[j_idx[k]] <= wb_done[alloc_new_tag[k]];
        end
      end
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
