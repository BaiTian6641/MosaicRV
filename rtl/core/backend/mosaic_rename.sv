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
// Optional EXT_ARCH_REGS=16 extends integer RAT to 48 entries (x0..x31 + e0..e7
// persistent + e8..e15 scratch) with 100% backward compatibility at default 0.
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*commit_ext_persist_*"
lint_off -rule PINMISSING -file "*" -match "*dbg_spec_map_ext*"
lint_off -rule PINMISSING -file "*" -match "*dbg_cmt_map_ext*"
`verilog
`endif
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
    parameter bit PIPE_RENAME = (LANES > 4),
    parameter bit DUAL_DST_MODE = (PIPE_RENAME &&
                                   (LANES == 2 * mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH) &&
                                   (COMMIT_LANES == 2 * mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH)),
    parameter bit EMIT_ALLOC_OLD = !DUAL_DST_MODE,
    parameter int unsigned INT_GEN_W = PIPE_RENAME ? 3 : REN_GEN_W,
    parameter bit KEEP_UNDO_GEN = !PIPE_RENAME,
    parameter int unsigned NUM_THREADS = 1,
    parameter int unsigned EXT_ARCH_REGS = 0,
    localparam int unsigned INT_ARCH_REGS = REN_ARCH_REGS + EXT_ARCH_REGS,
    localparam int unsigned INT_ARCH_W = (INT_ARCH_REGS <= 32) ? 5 : $clog2(INT_ARCH_REGS),
    localparam int unsigned EXT_DBG_N = (EXT_ARCH_REGS > 0) ? EXT_ARCH_REGS : 1,
    localparam int unsigned TID_W = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
    localparam int unsigned EWB_N = (EXTRA_WB > 0) ? EXTRA_WB : 1,
    localparam int unsigned CKPT_ID_W = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned CKPT_N = (NUM_BR_CKPT > 0) ? NUM_BR_CKPT : 1
) (
    input logic clk, rst,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic s1_fire_i = 1'b1,
    input logic s2_ready_i = 1'b1,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic alloc_req [0:LANES-1],
    input logic [4:0] alloc_rd [0:LANES-1],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic alloc_is_fp [0:LANES-1],
    /* verilator lint_on UNUSEDSIGNAL */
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
    /* verilator lint_off UNUSEDSIGNAL */
    input logic alloc_bias_mod_en_i = 1'b0,
    input logic [LANES-1:0] alloc_zero_idiom_i = '0,
    input logic [LANES-1:0] alloc_mv_en_i = '0,
    input logic [LANES*5-1:0] alloc_mv_src_i = '0,
    input logic [4:0] rs_addr [0:3*LANES-1],
    input logic rs_is_fp [0:3*LANES-1],
    /* verilator lint_on UNUSEDSIGNAL */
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
    /* verilator lint_off UNUSEDSIGNAL */
    input logic commit_is_fp [0:COMMIT_LANES-1],
    /* verilator lint_on UNUSEDSIGNAL */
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
    output logic [REN_JLEN_W-1:0] dbg_j_len,
    // Default-valued SMT thread-ID controls (100% PINMISSING-clean for NUM_THREADS==1 callers).
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [TID_W-1:0] alloc_tid_i = '0,
    input logic [TID_W-1:0] ret_tid_i = '0,
    input logic [TID_W-1:0] pflush_tid_i = '0,
    input logic [TID_W-1:0] recover_tid_i = '0,
    input logic recover_all_i = 1'b1,
    input logic [TID_W-1:0] dbg_tid_i = '0,
    // Optional W4 v4.0 48-RAT (`EXT_ARCH_REGS=16`) high-bit extension ports
    // (default '0 -> 100% backward-compatible with all existing 5-bit callers).
    input logic [LANES-1:0] alloc_rd_ext_i = '0,
    input logic [LANES-1:0] alloc_mv_src_ext_i = '0,
    input logic [3*LANES-1:0] rs_addr_ext_i = '0,
    input logic [COMMIT_LANES-1:0] commit_rd_ext_i = '0,
    // W4 v3.1 Phase 4B: 1-cycle atomic x2 (reg 2) <-> e6 (reg 38) rename swap
    // (0 physical tag alloc, 0 PRF copy, O(1) checkpoint + rollback + commit).
    input logic [LANES-1:0] swap_x2_e6_i = '0,
    input logic [COMMIT_LANES-1:0] commit_swap_x2_e6_i = '0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [COMMIT_LANES-1:0] commit_ext_persist_v_o,
    output logic [COMMIT_LANES-1:0][2:0] commit_ext_persist_idx_o,
    output logic [COMMIT_LANES-1:0][REN_TAG_W-1:0] commit_ext_persist_tag_o,
    output logic [EXT_DBG_N*(REN_TAG_W+REN_GEN_W)-1:0] dbg_spec_map_ext,
    output logic [EXT_DBG_N*(REN_TAG_W+REN_GEN_W)-1:0] dbg_cmt_map_ext
);
  localparam int unsigned ROW_W = (REN_ENTRIES / REN_BANKS <= 1) ? 1 : $clog2(REN_ENTRIES / REN_BANKS);
  localparam int unsigned JIDX_W = (REN_ROB <= 1) ? 1 : $clog2(REN_ROB);
  localparam int unsigned EFF_GEN_W = (INT_GEN_W < 1) ? 1 :
                                      ((INT_GEN_W > REN_GEN_W) ? REN_GEN_W : INT_GEN_W);
  localparam int unsigned MAP_W = REN_TAG_W + REN_GEN_W;
  localparam int unsigned IMAP_W = REN_TAG_W + EFF_GEN_W;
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
  localparam int unsigned LANE_IDX_W = (LANE_LOG > 0) ? LANE_LOG : 1;
  localparam int unsigned P1_SLICE_P2 = (REN_BANKS <= 2) ? 2 : ((REN_BANKS <= 4) ? 4 : ((REN_BANKS <= 8) ? 8 : 16));
  localparam int unsigned P1_SLICE_LOG = $clog2(P1_SLICE_P2);
  localparam int unsigned CL_P2 = (COMMIT_LANES <= 1) ? 1 : ((COMMIT_LANES <= 2) ? 2 : ((COMMIT_LANES <= 4) ? 4 : ((COMMIT_LANES <= 8) ? 8 : 16)));
  localparam int unsigned CL_LOG = (CL_P2 <= 1) ? 0 : $clog2(CL_P2);
  localparam bit HAS_SWAP_X2_E6 = (EXT_ARCH_REGS >= 16);
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [INT_ARCH_W-1:0] SWAP_REG_A = INT_ARCH_W'(2);
  localparam logic [INT_ARCH_W-1:0] SWAP_REG_B = HAS_SWAP_X2_E6 ? INT_ARCH_W'(38) : INT_ARCH_W'(2);
  /* verilator lint_on UNUSEDPARAM */
  generate
    if (LANES < 1 || LANES > 10 || COMMIT_LANES < 1 || COMMIT_LANES > 12) begin : g_bad_lanes
      mosaic_rename_contract_violation u_lanes();
    end
    if (REN_ENTRIES % REN_BANKS != 0 || (1 << REN_TAG_W) < REN_ENTRIES ||
        (1 << REN_BANK_W) < REN_BANKS || ROW_W + REN_BANK_W != REN_TAG_W ||
        REN_ARCH_REGS != 32 || (1 << (REN_TAG_W+1)) <= REN_ENTRIES) begin : g_bad_geometry
      mosaic_rename_contract_violation u_geometry();
    end
    if (NUM_THREADS < 1 || NUM_THREADS > 2) begin : g_bad_num_threads
      mosaic_rename_contract_violation u_num_threads();
    end
    if (EXT_ARCH_REGS != 0 && EXT_ARCH_REGS != 16) begin : g_bad_ext_arch
      mosaic_rename_contract_violation u_ext_arch();
    end
    if (REN_ENTRIES <= INT_ARCH_REGS) begin : g_bad_int_arch_prf
      mosaic_rename_contract_violation u_int_arch_prf();
    end
    if ((NUM_THREADS == 2) && (REN_ENTRIES <= (1 + 2 * (INT_ARCH_REGS - 1)))) begin : g_bad_smt_prf
      mosaic_rename_contract_violation u_smt_prf();
    end
  endgenerate

`ifdef MOSAIC_RENAME_MUTANT_SMT_FLUSH_LEAKS_SIBLING
  localparam bit REN_ISOLATE_TID = 1'b0;
`else
  localparam bit REN_ISOLATE_TID = 1'b1;
`endif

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

  function automatic logic [INT_ARCH_W-1:0] eff_int_idx(
      input logic ext_bit, input logic [4:0] raw_idx);
    if (EXT_ARCH_REGS == 0) begin
      eff_int_idx = INT_ARCH_W'(raw_idx);
    end else if (ext_bit) begin
      // Extended integer regs: 32..39 = e0..e7 (persistent), 40..47 = e8..e15 (scratch)
      eff_int_idx = INT_ARCH_W'({2'b10, raw_idx[3:0]});
    end else begin
      eff_int_idx = INT_ARCH_W'({1'b0, raw_idx});
    end
  endfunction

  logic [INT_ARCH_W-1:0] alloc_rd_eff  [0:LANES-1];
  logic [INT_ARCH_W-1:0] mv_src_eff    [0:LANES-1];
  logic [INT_ARCH_W-1:0] rs_addr_eff   [0:3*LANES-1];
  logic [INT_ARCH_W-1:0] commit_rd_eff [0:COMMIT_LANES-1];
  always_comb begin : comb_eff_arch_idx
    for (int unsigned k = 0; k < LANES; k++) begin
      logic k_fp;
      k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
      alloc_rd_eff[k] = k_fp ? INT_ARCH_W'(alloc_rd[k])
                             : eff_int_idx(alloc_rd_ext_i[k], alloc_rd[k]);
      mv_src_eff[k]   = eff_int_idx(alloc_mv_src_ext_i[k], alloc_mv_src_i[5*k +: 5]);
    end
    for (int unsigned s = 0; s < 3*LANES; s++) begin
      rs_addr_eff[s] = rs_is_fp[s] ? INT_ARCH_W'(rs_addr[s])
                                   : eff_int_idx(rs_addr_ext_i[s], rs_addr[s]);
    end
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      logic k_fp;
      k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
      commit_rd_eff[k] = k_fp ? INT_ARCH_W'(commit_rd[k])
                              : eff_int_idx(commit_rd_ext_i[k], commit_rd[k]);
    end
  end

  // Persistent extended integer register (e0..e7 = 32..39) commit telemetry for UVRF mirror
  always_comb begin : comb_commit_ext_persist
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      logic k_fp;
      logic is_e0_e7;
      k_fp     = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
      is_e0_e7 = (EXT_ARCH_REGS > 0) && commit_accepted[k] && !k_fp &&
                 commit_rd_ext_i[k] && !commit_rd[k][3];
      commit_ext_persist_v_o[k]   = is_e0_e7;
      commit_ext_persist_idx_o[k] = is_e0_e7 ? commit_rd[k][2:0] : 3'd0;
      commit_ext_persist_tag_o[k] = is_e0_e7 ? commit_tag[k] : '0;
    end
  end

  if (NUM_THREADS <= 1) begin : g_st
  logic [REN_TAG_W-1:0] spec_map [INT_ARCH_REGS], spec_map_q [INT_ARCH_REGS];
  logic [EFF_GEN_W-1:0] spec_gen [INT_ARCH_REGS], spec_gen_q [INT_ARCH_REGS];
  logic [REN_TAG_W-1:0] cmt_map [INT_ARCH_REGS], cmt_map_q [INT_ARCH_REGS];
  logic [EFF_GEN_W-1:0] cmt_gen [INT_ARCH_REGS], cmt_gen_q [INT_ARCH_REGS];
  logic [REN_TAG_W-1:0] spec_map_fp [REN_ARCH_REGS], spec_map_fp_q [REN_ARCH_REGS];
  logic [EFF_GEN_W-1:0] spec_gen_fp [REN_ARCH_REGS], spec_gen_fp_q [REN_ARCH_REGS];
  logic [REN_TAG_W-1:0] cmt_map_fp [REN_ARCH_REGS], cmt_map_fp_q [REN_ARCH_REGS];
  logic [EFF_GEN_W-1:0] cmt_gen_fp [REN_ARCH_REGS], cmt_gen_fp_q [REN_ARCH_REGS];
  logic [REN_ENTRIES-1:0] free_bits, free_q, gen_valid, genv_q, wb_done, wbd_q;
  logic [REN_ENTRIES-1:0] cmt_owned, cmt_owned_q;
  logic [EFF_GEN_W-1:0] gen [REN_ENTRIES], gen_q [REN_ENTRIES], gen_next_c [REN_ENTRIES];
  logic [REN_ENTRIES-1:0] wb_ever_c;
  logic [EFF_GEN_W-1:0]   wb_gen_c [REN_ENTRIES];
  logic [REN_TAG_W-1:0] alloc_ptr, alloc_ptr_q;
  // Compact FIFO of live uncommitted (tag, gen) pairs for retirement drain only;
  // squash recovery uses O(1) per-tag undo snapshots (u_live/u_prev_*) with zero
  // combinational journal-unwind loop.
  logic [REN_ENTRIES-1:0] u_live, u_live_base, u_live_q;
  logic [REN_ENTRIES-1:0] u_prev_valid, u_prev_wb;
  logic [EFF_GEN_W-1:0] u_undo_gen_c [REN_ENTRIES];
  logic [REN_ENTRIES-1:0] u_cap_mask_c;
  logic [JIDX_W-1:0] j_head, j_head_q;
  logic [REN_JLEN_W-1:0] j_len, j_len_q;
  logic ckpt_seen, ckpt_at_boundary, j_overflow, j_overflow_q;
  logic j_empty_now, spec_eq_cmt;
  logic br_rec_eff;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [JSEQ_W-1:0] j_head_seq, j_head_seq_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [REN_ENTRIES-1:0] same_cycle_free_c;
  logic [REN_ENTRIES-1:0] s1_inflight_mask_c;
  logic [REN_ENTRIES-1:0] wb_not_active_c;
  logic [REN_ENTRIES-1:0] wb_set_mask_c;
  logic alloc_blocked;

  always_comb begin : gen_next_prep
    for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
      logic [EFF_GEN_W-1:0] g_inc;
      g_inc = gen_valid[t] ? (gen[t] + EFF_GEN_W'(1)) : '0;
      if ((EFF_GEN_W < REN_GEN_W) && wb_ever_c[t] && (g_inc == wb_gen_c[t])) begin
        gen_next_c[t] = g_inc + EFF_GEN_W'(1);
      end else begin
        gen_next_c[t] = g_inc;
      end
    end
  end

  assign wb_not_active_c = free_bits | s1_inflight_mask_c;
  assign br_rec_eff = (NUM_BR_CKPT > 0) && br_rec_valid_i && !flush_restore && !squash;
  assign j_empty_now = (ckpt_valid && !squash) || flush_restore || squash_accepted;
  assign alloc_blocked = squash || flush_restore || br_rec_eff;

  always_comb begin
    logic [INT_ARCH_REGS-1:0] neq_i_v;
    logic [REN_ARCH_REGS-1:0] neq_f_v;
    for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
      neq_i_v[a] = (spec_map[a] != cmt_map[a]) || (spec_gen[a] != cmt_gen[a]);
    end
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      neq_f_v[a] = (spec_map_fp[a] != cmt_map_fp[a]) || (spec_gen_fp[a] != cmt_gen_fp[a]);
    end
    spec_eq_cmt = !((|neq_i_v) || (|neq_f_v));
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

`ifdef MOSAIC_RENAME_MUTANT_NO_GEN_CHECK
  assign wb_stale = wb_valid && (int'(wb_tag) >= REN_ENTRIES || !gen_valid[wb_tag] || wb_not_active_c[wb_tag]);
  assign wb1_stale = wb1_valid && (int'(wb1_tag) >= REN_ENTRIES || !gen_valid[wb1_tag] || wb_not_active_c[wb1_tag]);
  assign free_stale = free_valid && (int'(free_tag) >= REN_ENTRIES || !gen_valid[free_tag]);
`else
  assign wb_stale = wb_valid && (int'(wb_tag) >= REN_ENTRIES || !gen_valid[wb_tag] || wb_not_active_c[wb_tag] || !gen_eq_ext(wb_gen, gen[wb_tag]));
  assign wb1_stale = wb1_valid && (int'(wb1_tag) >= REN_ENTRIES || !gen_valid[wb1_tag] || wb_not_active_c[wb1_tag] || !gen_eq_ext(wb1_gen, gen[wb1_tag]));
  assign free_stale = free_valid && (int'(free_tag) >= REN_ENTRIES || !gen_valid[free_tag] || !gen_eq_ext(free_gen, gen[free_tag]));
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
          stale_p = wbx_valid[p] && (int'(t) >= REN_ENTRIES || !gen_valid[t] || wb_not_active_c[t]);
`else
          stale_p = wbx_valid[p] && (int'(t) >= REN_ENTRIES || !gen_valid[t] || wb_not_active_c[t] || !gen_eq_ext(g, gen[t]));
`endif
          wbx_stale[p] = stale_p;
          begin : b_wbx_dup
            logic [EWB_N-1:0] dup_q_v;
            dup_q_v = '0;
            for (int unsigned q = 0; q < p; q++) begin
              dup_q_v[q] = acc_v[q] && (t == wbx_tag[q*REN_TAG_W +: REN_TAG_W]);
            end
            dup_prior = (wb_accepted && (t == wb_tag)) || (wb1_accepted && (t == wb1_tag)) || (|dup_q_v);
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

  always_comb begin : wb_set_prep
    wb_set_mask_c = '0;
    if (wb_accepted)  wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb_tag);
    if (wb1_accepted) wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb1_tag);
    if (EXTRA_WB > 0) begin : g_wbd_extra_shared
      for (int p = 0; p < int'(EXTRA_WB); p++) begin
        if (wbx_accepted[p]) begin
          wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wbx_tag[p*REN_TAG_W +: REN_TAG_W]);
        end
      end
    end
  end

    if (!PIPE_RENAME) begin : g_pipe0
      logic [REN_TAG_W-1:0] j_tag [REN_ROB];
      logic [EFF_GEN_W-1:0] j_gen [REN_ROB];
      logic j_push [0:LANES-1];
      logic [JIDX_W-1:0] j_idx [0:LANES-1];
      logic [JSEQ_W-1:0] j_tail_pre_alloc_c;
      logic [REN_JLEN_W-1:0] rec_squash_cnt_c;
      logic [REN_TAG_W-1:0] rec_spec_map_c [INT_ARCH_REGS], rec_spec_map_fp_c [REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0] rec_spec_gen_c [INT_ARCH_REGS], rec_spec_gen_fp_c [REN_ARCH_REGS];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [REN_TAG_W-1:0] post_map_c [0:LANES-1][INT_ARCH_REGS], post_map_fp_c [0:LANES-1][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0] post_gen_c [0:LANES-1][INT_ARCH_REGS], post_gen_fp_c [0:LANES-1][REN_ARCH_REGS];
      logic [JSEQ_W-1:0] post_j_seq_c [0:LANES-1];
      logic [REN_ENTRIES-1:0] post_free_c [0:LANES-1];
      logic [REN_ENTRIES-1:0] rec_free_bits_c, rec_free_no_since_c;
      logic [REN_ENTRIES-1:0] bias_bank_mask [0:LANES-1];
      /* verilator lint_on UNUSEDSIGNAL */
      logic wants_tag [0:LANES-1];
      logic [LANES-1:0] alloc_zero_eff, alloc_mv_eff;
      logic [LANES-1:0] swap_req_c, swap_eff_c;
      logic [COMMIT_LANES-1:0] commit_swap_eff_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [REN_TAG_W-1:0] pre_x2_tag_c  [0:LANES-1], pre_e6_tag_c  [0:LANES-1];
      logic [EFF_GEN_W-1:0] pre_x2_gen_c  [0:LANES-1], pre_e6_gen_c  [0:LANES-1];
      logic [LANES-1:0]     pre_x2_byp_c, pre_e6_byp_c;
      logic [REN_TAG_W-1:0] post_x2_tag_c [0:LANES-1], post_e6_tag_c [0:LANES-1];
      logic [EFF_GEN_W-1:0] post_x2_gen_c [0:LANES-1], post_e6_gen_c [0:LANES-1];
      /* verilator lint_on UNUSEDSIGNAL */
      logic [REN_TAG_W-1:0] mv_tag_c [0:LANES-1];
      logic [EFF_GEN_W-1:0] mv_gen_c [0:LANES-1];
      logic [EFF_GEN_W-1:0] alloc_new_gen_i [0:LANES-1];
      logic group_prefix, group_enough;
      int unsigned group_need;
      logic [REN_TAG_W-1:0] cmt_old_tag [0:COMMIT_LANES-1];
      logic [EFF_GEN_W-1:0] cmt_old_gen [0:COMMIT_LANES-1];
      logic commit_supersedes [0:COMMIT_LANES-1];

      assign s1_inflight_mask_c = '0;
      assign free_count = count_free(free_bits);
      // Conservative: same-cycle retire slots/tags are not used by allocation.
      assign journal_free_count = j_empty_now ? REN_JLEN_W'(REN_ROB) : REN_JLEN_W'(REN_ROB) - j_len;
      always_comb begin : group_preflight
    logic seen_swap_v;
    group_need = 0;
    group_prefix = 1'b1;
    seen_swap_v = 1'b0;
    for (int unsigned k = 0; k < LANES; k++) begin
      logic swap_k, elim_k;
      swap_k = HAS_SWAP_X2_E6 && alloc_req[k] && swap_x2_e6_i[k];
      swap_req_c[k] = swap_k;
      elim_k = !swap_k && !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) &&
               (alloc_zero_idiom_i[k] || (alloc_mv_en_i[k] && !seen_swap_v));
      wants_tag[k] = alloc_req[k] && !swap_k && (alloc_is_fp[k] || ((alloc_rd_eff[k] != '0) && !elim_k));
      group_need += int'(wants_tag[k]);
      if (k > 0 && alloc_req[k] && !alloc_req[k-1]) group_prefix = 1'b0;
      seen_swap_v = seen_swap_v | swap_k;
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
          enough = free_count != 0 || alloc_rd_eff[k] == '0;
`endif
          alloc_squashed[k] = alloc_req[k] && alloc_blocked;
          alloc_is_x0[k] = alloc_req[k] && alloc_rd_eff[k] == '0 && !alloc_is_fp[k] && !alloc_blocked;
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
          alloc_new_gen_i[k] = gen_next_c[alloc_new_tag[k]];
`ifdef MOSAIC_RENAME_MUTANT_BIAS_ARCH
          if (k == 0) alloc_new_gen_i[k] = gen_next_c[unbiased];
`endif
          alloc_new_gen[k] = zext_gen(alloc_new_gen_i[k]);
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
          enough = free_count != 0 || alloc_rd_eff[k] == '0;
`endif
          alloc_squashed[k] = alloc_req[k] && alloc_blocked;
          alloc_is_x0[k] = alloc_req[k] && alloc_rd_eff[k] == '0 && !alloc_is_fp[k] && !alloc_blocked;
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
          alloc_new_gen_i[k] = gen_next_c[alloc_new_tag[k]];
          alloc_new_gen[k] = zext_gen(alloc_new_gen_i[k]);
        end
      end
    end

  always_comb begin : elim_prep
    logic seen_swap_v;
    seen_swap_v = 1'b0;
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_zero_eff[k] = alloc_accepted[k] && !swap_req_c[k] && !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) &&
                          alloc_zero_idiom_i[k];
      alloc_mv_eff[k]   = alloc_accepted[k] && !swap_req_c[k] && !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) &&
                          !alloc_zero_idiom_i[k] && alloc_mv_en_i[k] && !seen_swap_v;
      mv_tag_c[k]       = spec_map[mv_src_eff[k]];
      mv_gen_c[k]       = spec_gen[mv_src_eff[k]];
      seen_swap_v       = seen_swap_v | swap_req_c[k];
    end
  end

  always_comb begin : p0_swap_track
    logic [REN_TAG_W-1:0] ta, tb, tmp_t;
    logic [EFF_GEN_W-1:0] ga, gb, tmp_g;
    logic                 ba, bb, tmp_b;
    ta = spec_map[SWAP_REG_A]; ga = spec_gen[SWAP_REG_A]; ba = 1'b0;
    tb = spec_map[SWAP_REG_B]; gb = spec_gen[SWAP_REG_B]; bb = 1'b0;
    tmp_t = '0; tmp_g = '0; tmp_b = 1'b0;
    for (int unsigned k = 0; k < LANES; k++) begin
      swap_eff_c[k]   = HAS_SWAP_X2_E6 && alloc_accepted[k] && swap_x2_e6_i[k];
      pre_x2_tag_c[k] = ta; pre_x2_gen_c[k] = ga; pre_x2_byp_c[k] = ba;
      pre_e6_tag_c[k] = tb; pre_e6_gen_c[k] = gb; pre_e6_byp_c[k] = bb;
      if (swap_eff_c[k]) begin
        tmp_t = ta; tmp_g = ga; tmp_b = ba;
        ta    = tb; ga    = gb; ba    = bb;
        tb    = tmp_t; gb = tmp_g; bb = tmp_b;
      end else if (HAS_SWAP_X2_E6 && !alloc_is_fp[k] &&
                   (alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k])) begin
        if (alloc_rd_eff[k] == SWAP_REG_A) begin
          ta = alloc_zero_eff[k] ? '0 : (alloc_mv_eff[k] ? mv_tag_c[k] : alloc_new_tag[k]);
          ga = alloc_zero_eff[k] ? '0 : (alloc_mv_eff[k] ? mv_gen_c[k] : alloc_new_gen_i[k]);
          ba = alloc_new_valid[k];
        end else if (alloc_rd_eff[k] == SWAP_REG_B) begin
          tb = alloc_zero_eff[k] ? '0 : (alloc_mv_eff[k] ? mv_tag_c[k] : alloc_new_tag[k]);
          gb = alloc_zero_eff[k] ? '0 : (alloc_mv_eff[k] ? mv_gen_c[k] : alloc_new_gen_i[k]);
          bb = alloc_new_valid[k];
        end
      end
      post_x2_tag_c[k] = ta; post_x2_gen_c[k] = ga;
      post_e6_tag_c[k] = tb; post_e6_gen_c[k] = gb;
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_old_valid[k] = alloc_new_valid[k];
      alloc_old_tag[k]   = alloc_is_fp[k] ? spec_map_fp[alloc_rd[k]] : spec_map[alloc_rd_eff[k]];
      alloc_old_gen[k]   = zext_gen(alloc_is_fp[k] ? spec_gen_fp[alloc_rd[k]] : spec_gen[alloc_rd_eff[k]]);
`ifndef MOSAIC_RENAME_MUTANT_WAW_OLD_FROM_MAP
      if (HAS_SWAP_X2_E6 && !alloc_is_fp[k] && (alloc_rd_eff[k] == SWAP_REG_A)) begin
        alloc_old_tag[k] = pre_x2_tag_c[k];
        alloc_old_gen[k] = zext_gen(pre_x2_gen_c[k]);
      end else if (HAS_SWAP_X2_E6 && !alloc_is_fp[k] && (alloc_rd_eff[k] == SWAP_REG_B)) begin
        alloc_old_tag[k] = pre_e6_tag_c[k];
        alloc_old_gen[k] = zext_gen(pre_e6_gen_c[k]);
      end else begin
        for (int unsigned j = 0; j < k; j++) begin
          if ((alloc_new_valid[j] || alloc_zero_eff[j] || alloc_mv_eff[j]) &&
              alloc_rd_eff[j] == alloc_rd_eff[k] && alloc_is_fp[j] == alloc_is_fp[k]) begin
            alloc_old_tag[k] = alloc_zero_eff[j] ? '0 : (alloc_mv_eff[j] ? mv_tag_c[j] : alloc_new_tag[j]);
            alloc_old_gen[k] = alloc_zero_eff[j] ? '0 : (alloc_mv_eff[j] ? zext_gen(mv_gen_c[j]) : alloc_new_gen[j]);
          end
        end
      end
`endif
    end
  end

  always_comb begin
    for (int unsigned s = 0; s < 3*LANES; s++) begin
      rs_tag[s] = rs_is_fp[s] ? spec_map_fp[rs_addr[s]] : spec_map[rs_addr_eff[s]];
      rs_gen[s] = zext_gen(rs_is_fp[s] ? spec_gen_fp[rs_addr[s]] : spec_gen[rs_addr_eff[s]]);
      rs_bypass[s] = 1'b0;
`ifndef MOSAIC_RENAME_MUTANT_NO_BYPASS
      if (HAS_SWAP_X2_E6 && !rs_is_fp[s] && (rs_addr_eff[s] == SWAP_REG_A)) begin
        rs_tag[s]    = pre_x2_tag_c[s/3];
        rs_gen[s]    = zext_gen(pre_x2_gen_c[s/3]);
        rs_bypass[s] = pre_x2_byp_c[s/3];
      end else if (HAS_SWAP_X2_E6 && !rs_is_fp[s] && (rs_addr_eff[s] == SWAP_REG_B)) begin
        rs_tag[s]    = pre_e6_tag_c[s/3];
        rs_gen[s]    = zext_gen(pre_e6_gen_c[s/3]);
        rs_bypass[s] = pre_e6_byp_c[s/3];
      end else begin
        for (int unsigned j = 0; j < s/3; j++) begin
          if (alloc_new_valid[j] && alloc_rd_eff[j] == rs_addr_eff[s] && alloc_is_fp[j] == rs_is_fp[s]) begin
            rs_tag[s] = alloc_new_tag[j];
            rs_gen[s] = alloc_new_gen[j];
            rs_bypass[s] = 1'b1;
          end else if (alloc_zero_eff[j] && alloc_rd_eff[j] == rs_addr_eff[s] && !rs_is_fp[s]) begin
            rs_tag[s] = '0;
            rs_gen[s] = '0;
            rs_bypass[s] = 1'b0;
          end else if (alloc_mv_eff[j] && alloc_rd_eff[j] == rs_addr_eff[s] && !rs_is_fp[s]) begin
            rs_tag[s] = mv_tag_c[j];
            rs_gen[s] = zext_gen(mv_gen_c[j]);
            rs_bypass[s] = 1'b0;
          end
        end
      end
`endif
`ifdef MOSAIC_RENAME_MUTANT_NO_BYPASS_LANE3
      if (s/3 == 3) begin
        rs_bypass[s] = 1'b0;
        rs_tag[s] = rs_is_fp[s] ? spec_map_fp[rs_addr[s]] : spec_map[rs_addr_eff[s]];
        rs_gen[s] = zext_gen(rs_is_fp[s] ? spec_gen_fp[rs_addr[s]] : spec_gen[rs_addr_eff[s]]);
      end
`endif
      // Integer tag 0 is permanently hardwired zero (x0 or zero-idiom alias).
      rs_is_x0[s] = !rs_is_fp[s] && ((rs_addr_eff[s] == '0) || (!rs_bypass[s] && (rs_tag[s] == '0)));
      rs_ready[s] = rs_is_x0[s] || (!rs_bypass[s] && wb_done[rs_tag[s]]);
      if (rs_is_x0[s]) begin
        rs_tag[s] = '0;
        rs_gen[s] = '0;
      end
    end
  end

  // Capture each release before applying its commit; never read a settled
  // post-bundle map to discover an intermediate WAW mapping. Parallel per-reg
  // update avoids chained COMMIT_LANES-deep barrel-write muxes on cmt_map_q.
  always_comb begin : commit_update
    logic [REN_TAG_W-1:0] cur_c2_t, cur_c38_t, tmp_ct;
    logic [EFF_GEN_W-1:0] cur_c2_g, cur_c38_g, tmp_cg;
    cur_c2_t  = '0; cur_c38_t = '0; tmp_ct = '0;
    cur_c2_g  = '0; cur_c38_g = '0; tmp_cg = '0;
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      commit_swap_eff_c[k] = HAS_SWAP_X2_E6 && commit_swap_x2_e6_i[k];
      commit_x0_dropped[k] = commit_valid[k] && !commit_swap_eff_c[k] && commit_rd_eff[k] == '0 && !commit_is_fp[k];
      commit_accepted[k] = commit_valid[k] && !commit_swap_eff_c[k] && (commit_rd_eff[k] != '0 || commit_is_fp[k]);
      cmt_old_tag[k] = commit_is_fp[k] ? cmt_map_fp[commit_rd[k]] : cmt_map[commit_rd_eff[k]];
      cmt_old_gen[k] = commit_is_fp[k] ? cmt_gen_fp[commit_rd[k]] : cmt_gen[commit_rd_eff[k]];
      for (int unsigned j = 0; j < k; j++) begin
        if (commit_accepted[j] && commit_rd_eff[j] == commit_rd_eff[k] && commit_is_fp[j] == commit_is_fp[k]) begin
`ifdef MOSAIC_RENAME_MUTANT_WAW_COMMIT2_PRE_MAP
          if (k != 1) begin
            cmt_old_tag[k] = commit_tag[j];
            cmt_old_gen[k] = commit_gen[j][EFF_GEN_W-1:0];
          end
`else
          cmt_old_tag[k] = commit_tag[j];
          cmt_old_gen[k] = commit_gen[j][EFF_GEN_W-1:0];
`endif
        end
      end
    end
    for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
      cmt_map_q[a] = cmt_map[a]; cmt_gen_q[a] = cmt_gen[a];
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (commit_accepted[k] && !commit_is_fp[k] && (commit_rd_eff[k] == INT_ARCH_W'(a))) begin
          cmt_map_q[a] = commit_tag[k]; cmt_gen_q[a] = commit_gen[k][EFF_GEN_W-1:0];
        end
      end
    end
    if (HAS_SWAP_X2_E6 && (|commit_swap_eff_c)) begin
      cur_c2_t  = cmt_map[SWAP_REG_A]; cur_c2_g  = cmt_gen[SWAP_REG_A];
      cur_c38_t = cmt_map[SWAP_REG_B]; cur_c38_g = cmt_gen[SWAP_REG_B];
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (commit_swap_eff_c[k]) begin
          tmp_ct    = cur_c2_t;  tmp_cg    = cur_c2_g;
          cur_c2_t  = cur_c38_t; cur_c2_g  = cur_c38_g;
          cur_c38_t = tmp_ct;    cur_c38_g = tmp_cg;
        end else if (commit_accepted[k] && !commit_is_fp[k]) begin
          if (commit_rd_eff[k] == SWAP_REG_A) begin
            cmt_old_tag[k] = cur_c2_t; cmt_old_gen[k] = cur_c2_g;
            cur_c2_t = commit_tag[k]; cur_c2_g = commit_gen[k][EFF_GEN_W-1:0];
          end else if (commit_rd_eff[k] == SWAP_REG_B) begin
            cmt_old_tag[k] = cur_c38_t; cmt_old_gen[k] = cur_c38_g;
            cur_c38_t = commit_tag[k]; cur_c38_g = commit_gen[k][EFF_GEN_W-1:0];
          end
        end
      end
      cmt_map_q[SWAP_REG_A] = cur_c2_t;  cmt_gen_q[SWAP_REG_A] = cur_c2_g;
      cmt_map_q[SWAP_REG_B] = cur_c38_t; cmt_gen_q[SWAP_REG_B] = cur_c38_g;
    end
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      cmt_map_fp_q[a] = cmt_map_fp[a]; cmt_gen_fp_q[a] = cmt_gen_fp[a];
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        if (commit_accepted[k] && commit_is_fp[k] && (commit_rd[k] == 5'(a))) begin
          cmt_map_fp_q[a] = commit_tag[k]; cmt_gen_fp_q[a] = commit_gen[k][EFF_GEN_W-1:0];
        end
      end
    end
    // Refcount-free, leak-free alias guard: release cmt_old_tag[k] iff no
    // committed integer register still maps to it after this commit bundle.
    for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
      logic [INT_ARCH_REGS-1:1] alias_hit_v;
      logic still_aliased_v;
      alias_hit_v = '0;
      for (int unsigned a = 1; a < INT_ARCH_REGS; a++) begin
        alias_hit_v[a] = (cmt_map_q[a] == cmt_old_tag[k]);
      end
      still_aliased_v = commit_accepted[k] && !commit_is_fp[k] && (cmt_old_tag[k] != '0) && (|alias_hit_v);
      commit_supersedes[k] = commit_accepted[k] && cmt_old_tag[k] != 0 &&
          (cmt_old_tag[k] != commit_tag[k] || !gen_eq_ext(commit_gen[k], cmt_old_gen[k])) &&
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

  always_comb begin : masks
    logic [REN_ENTRIES-1:0] alloc_mask_all, alloc_mask_lane;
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
          gen_q[t] = alloc_new_gen_i[k];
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
            gen_eq_ext(commit_gen[k], gen[t])) begin
          same_cycle_ret_c[t] = 1'b1;
        end
      end
      if (squash_accepted && u_live[t] && !same_cycle_ret_c[t]) begin
        free_q[t] = 1'b1;
        gen_q[t]  = u_undo_gen_c[t];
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

    wbd_q = wbd_q | wb_set_mask_c;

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
    for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
      logic [REN_TAG_W-1:0] base_i;
      logic [EFF_GEN_W-1:0] base_gi;
      logic [LP2-1:0] hit_i;
      logic [IMAP_W-1:0] ti [0:LP2-1];
      base_i  = spec_map[a];    base_gi = spec_gen[a];
      if (br_rec_eff) begin
        base_i  = rec_spec_map_c[a];    base_gi = rec_spec_gen_c[a];
      end
      if (squash_accepted) begin
        base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
      end
`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_SPEC
      if (flush_restore) begin
        base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
      end
`endif
      // Balanced binary priority-mux tree (youngest/highest lane wins): O(log LANES).
      hit_i = '0;
      for (int unsigned k = 0; k < LP2; k++) ti[k] = '0;
      for (int unsigned k = 0; k < LANES; k++) begin
        logic rd_eq_i;
        logic [REN_TAG_W-1:0] new_t_i;
        logic [EFF_GEN_W-1:0] new_g_i;
        rd_eq_i = (alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k]) &&
                  (alloc_rd_eff[k] == INT_ARCH_W'(a)) && !alloc_is_fp[k];
        new_t_i = alloc_zero_eff[k] ? {REN_TAG_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_tag_c[k] : alloc_new_tag[k]);
        new_g_i = alloc_zero_eff[k] ? {EFF_GEN_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_gen_c[k] : alloc_new_gen_i[k]);
        hit_i[k] = rd_eq_i;
        ti[k]    = {new_g_i, new_t_i};
      end
      for (int lvl = 0; lvl < int'(LLOG); lvl++) begin
        for (int unsigned i = 0; i < (LP2 >> (lvl + 1)); i++) begin
          ti[i]    = hit_i[2*i + 1] ? ti[2*i + 1] : ti[2*i];
          hit_i[i] = hit_i[2*i + 1] | hit_i[2*i];
        end
      end
      {spec_gen_q[a], spec_map_q[a]} = hit_i[0] ? ti[0] : {base_gi, base_i};

      if (NUM_BR_CKPT > 0) begin : g_post_snap_i
        logic [REN_TAG_W-1:0] m_i;
        logic [EFF_GEN_W-1:0] g_i;
        m_i = base_i; g_i = base_gi;
        for (int unsigned k = 0; k < LANES; k++) begin
          if ((alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k]) &&
              !alloc_is_fp[k] && (alloc_rd_eff[k] == INT_ARCH_W'(a))) begin
            m_i = alloc_zero_eff[k] ? {REN_TAG_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_tag_c[k] : alloc_new_tag[k]);
            g_i = alloc_zero_eff[k] ? {EFF_GEN_W{1'b0}}
                : (alloc_mv_eff[k]  ? mv_gen_c[k] : alloc_new_gen_i[k]);
          end
          post_map_c[k][a] = m_i; post_gen_c[k][a] = g_i;
        end
      end else begin : g_no_post_snap_i
        for (int unsigned k = 0; k < LANES; k++) begin
          post_map_c[k][a] = '0; post_gen_c[k][a] = '0;
        end
      end
    end
    if (HAS_SWAP_X2_E6 && (|swap_eff_c)) begin
      spec_map_q[SWAP_REG_A] = post_x2_tag_c[LANES-1];
      spec_gen_q[SWAP_REG_A] = post_x2_gen_c[LANES-1];
      spec_map_q[SWAP_REG_B] = post_e6_tag_c[LANES-1];
      spec_gen_q[SWAP_REG_B] = post_e6_gen_c[LANES-1];
      if (NUM_BR_CKPT > 0) begin : g_post_snap_swap
        for (int unsigned k = 0; k < LANES; k++) begin
          post_map_c[k][SWAP_REG_A] = post_x2_tag_c[k];
          post_gen_c[k][SWAP_REG_A] = post_x2_gen_c[k];
          post_map_c[k][SWAP_REG_B] = post_e6_tag_c[k];
          post_gen_c[k][SWAP_REG_B] = post_e6_gen_c[k];
        end
      end
    end
    for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
      logic [REN_TAG_W-1:0] base_f;
      logic [EFF_GEN_W-1:0] base_gf;
      logic [LP2-1:0] hit_f;
      logic [IMAP_W-1:0] tf [0:LP2-1];
      base_f = spec_map_fp[a]; base_gf = spec_gen_fp[a];
      if (br_rec_eff) begin
        base_f = rec_spec_map_fp_c[a]; base_gf = rec_spec_gen_fp_c[a];
      end
      if (squash_accepted) begin
        base_f = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
      end
`ifndef MOSAIC_RENAME_MUTANT_FLUSH_NO_SPEC
      if (flush_restore) begin
        base_f = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
      end
`endif
      hit_f = '0;
      for (int unsigned k = 0; k < LP2; k++) tf[k] = '0;
      for (int unsigned k = 0; k < LANES; k++) begin
        logic rd_eq_f;
        rd_eq_f  = alloc_new_valid[k] && (alloc_rd[k] == 5'(a)) && alloc_is_fp[k];
        hit_f[k] = rd_eq_f;
        tf[k]    = {alloc_new_gen_i[k], alloc_new_tag[k]};
      end
      for (int lvl = 0; lvl < int'(LLOG); lvl++) begin
        for (int unsigned i = 0; i < (LP2 >> (lvl + 1)); i++) begin
          tf[i]    = hit_f[2*i + 1] ? tf[2*i + 1] : tf[2*i];
          hit_f[i] = hit_f[2*i + 1] | hit_f[2*i];
        end
      end
      {spec_gen_fp_q[a], spec_map_fp_q[a]} = hit_f[0] ? tf[0] : {base_gf, base_f};

      if (NUM_BR_CKPT > 0) begin : g_post_snap_f
        logic [REN_TAG_W-1:0] m_f;
        logic [EFF_GEN_W-1:0] g_f;
        m_f = base_f; g_f = base_gf;
        for (int unsigned k = 0; k < LANES; k++) begin
          if (alloc_new_valid[k] && alloc_is_fp[k] && (alloc_rd[k] == 5'(a))) begin
            m_f = alloc_new_tag[k]; g_f = alloc_new_gen_i[k];
          end
          post_map_fp_c[k][a] = m_f; post_gen_fp_c[k][a] = g_f;
        end
      end else begin : g_no_post_snap_f
        for (int unsigned k = 0; k < LANES; k++) begin
          post_map_fp_c[k][a] = '0; post_gen_fp_c[k][a] = '0;
        end
      end
    end
  end

  always_comb begin : journal
    logic [JIDX_W-1:0] tail;
    logic [JSEQ_W-1:0] seq_v;
    logic [REN_TAG_W-1:0] head_tag_c [0:COMMIT_LANES-1];
    logic [EFF_GEN_W-1:0] head_gen_c [0:COMMIT_LANES-1];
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
          head_tag_c[pidx] == commit_tag[k] && gen_eq_ext(commit_gen[k], head_gen_c[pidx])) begin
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
        if (pop_valid_c[k] && commit_tag[k] == REN_TAG_W'(t) && gen_eq_ext(commit_gen[k], gen[t])) begin
          u_live_base[t] = 1'b0;
        end
      end
    end
    u_cap_mask_c = j_push_mask_c & ~u_live_base;
    u_live_q     = (br_rec_eff ? (u_live_base & ~rec_free_bits_c) : u_live_base) | j_push_mask_c;
  end

  always_ff @(posedge clk) begin : p0_j_write_ff
    if (!rst) begin
      for (int unsigned k = 0; k < LANES; k++) begin
        if (j_push[k]) begin
          j_tag[j_idx[k]] <= alloc_new_tag[k];
          j_gen[j_idx[k]] <= alloc_new_gen_i[k];
        end
      end
    end
  end

    if (NUM_BR_CKPT > 0) begin : g_br_ckpt
      logic [REN_TAG_W-1:0]   ckpt_spec_map [CKPT_N][INT_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   ckpt_spec_gen [CKPT_N][INT_ARCH_REGS];
      logic [REN_TAG_W-1:0]   ckpt_spec_map_fp [CKPT_N][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   ckpt_spec_gen_fp [CKPT_N][REN_ARCH_REGS];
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
            for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
              ckpt_spec_map[cid_v][a]    <= post_map_c[k][a];
              ckpt_spec_gen[cid_v][a]    <= post_gen_c[k][a];
            end
            for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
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
      for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_rec_map_i
        assign rec_spec_map_c[a] = ckpt_spec_map[br_rec_id_i][a];
        assign rec_spec_gen_c[a] = ckpt_spec_gen[br_rec_id_i][a];
      end
      for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rec_map_f
        assign rec_spec_map_fp_c[a] = ckpt_spec_map_fp[br_rec_id_i][a];
        assign rec_spec_gen_fp_c[a] = ckpt_spec_gen_fp[br_rec_id_i][a];
      end
    end else begin : g_no_br_ckpt
      assign j_head_seq = '0;
      assign rec_squash_cnt_c = '0;
      assign rec_free_bits_c     = '0;
      assign rec_free_no_since_c = '0;
      for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_rec_zero_i
        assign rec_spec_map_c[a] = '0;
        assign rec_spec_gen_c[a] = '0;
      end
      for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rec_zero_f
        assign rec_spec_map_fp_c[a] = '0;
        assign rec_spec_gen_fp_c[a] = '0;
      end
    end
  end else begin : g_pipe1
    // =========================================================================
    // Wave 15A-3: 2-Stage Pipelined Rename (PIPE_RENAME=1)
    //
    // Pedagogical Design Notes (UW-Madison ECE 551 Synthesis + ECE 552 Microarch):
    // 1. Original Critical Path (`168.3 MHz` N45 / `41.0 MHz` Sky130HD on W4 8-lane):
    //    Single-cycle rename (`PIPE_RENAME=0`) serialized five stateful steps in
    //    one clock period: (a) 8-lane free-list bank scan & tag allocation,
    //    (b) intra-group RAW/WAW/move-elim dependency resolution, (c) 24-read-port
    //    speculative RAT lookup + 8-lane RAT writeback, (d) O(1) branch checkpoint
    //    snapshot, and (e) 8-lane commit alias-check + free-list return.
    // 2. Why Synthesis / P&R Cannot Auto-Fix This (ECE 551):
    //    Automatic register retiming cannot split across the `free_bits` and
    //    `spec_map` single-cycle feedback loops, nor can ABC/OpenROAD invent
    //    structural parallelism such as a 2-level 4-bit bank popcount, rotating
    //    Kogge-Stone prefix sum (`s_excl`/`s_base`), fused `s_take_tot` + late-data
    //    `rank_oh & take_gt` clearing, or the recovery popcount identity
    //    `popcnt(A | B) = popcnt(A) + popcnt(B & ~A)` (which runs the 128-bit
    //    recovery popcount in parallel with C2 commit alias checks).
    // 3. Stage Boundary, Hazard & Flush Contract (ECE 552):
    //    - Stage 1 (Rename-1): Parallel bank-rank free-list pre-allocation
    //      (clears `free_bits` & decrements `free_count_q` immediately),
    //      intra-group RAW/WAW/arch-reg winner matrix, and zero/move-elim
    //      classification -> registered into `ren_s1_*_q`. Stage-1 defers the
    //      final `bank_nth_row[sel_bank][sel_tr]` tag mux to Stage 2.
    //    - Stage 2 (Rename-2): Reads `spec_map`/`spec_gen` (already updated by
    //      the immediately preceding bundle's Stage 2 at the clock edge, so
    //      back-to-back inter-bundle RAW hazards resolve with ZERO bubbles!),
    //      merges intra-group RAW/WAW/move-elim bypasses, updates `spec_map`,
    //      captures O(1) `br_ckpt` snapshots (using a 2-level kept fanout tree
    //      on `ck_take_v`), and runs 2-stage pipelined commit-free (C1 updates
    //      `cmt_map`; C2 checks aliasing against registered `cmt_map` & frees).
    //    - Backpressure & 0-Leak Recovery: `s2_ready_i=0` stalls Stage 1 cleanly
    //      (`s1_can_adv_c`); any `flush_restore`, `squash`, or `br_rec_valid_i`
    //      squashes `ren_s1_valid_q <= 0` in 1 cycle and returns all in-flight
    //      `ren_s1_alloc_mask_q` tags with 0 leaks (`free_count_q` stays exact).
    //    - Iron Law Trade-off: Adds +1 pipeline stage on branch mispredicts
    //      (`-0.75%` CoreMark IPC standalone on W4-MCU, fully offset by 3-LSU)
    //      while lifting W4 8-lane Fmax `2.19x` (`168.3 -> 368.9 MHz` N45,
    //      `41.0 -> 82.7 MHz` Sky130HD; `W1 PIPE_RENAME=0` stays `528.3 MHz`).
    // =========================================================================
    localparam int unsigned JPO_W         = $clog2(COMMIT_LANES + 1);
    localparam int unsigned BANK_ROWS     = REN_ENTRIES / REN_BANKS;
    localparam int unsigned BCNT_W        = $clog2(BANK_ROWS + 1);
    localparam int unsigned N_NIB         = (BANK_ROWS + 3) / 4;
    localparam int unsigned N_NIB_P2      = (N_NIB <= 2) ? 2 :
                                            ((N_NIB <= 4) ? 4 :
                                            ((N_NIB <= 8) ? 8 :
                                            ((N_NIB <= 16) ? 16 : 32)));
    localparam int unsigned N_NIB_LOG     = $clog2(N_NIB_P2);

    function automatic logic [LANES-1:0] oh_conv(
        input logic [LANES-1:0] a, input logic [LANES-1:0] b);
      logic [LANES-1:0] res;
      for (int unsigned p = 0; p < LANES; p++) begin
        logic [LANES-1:0] terms;
        terms = '0;
        for (int unsigned i = 0; i <= p; i++) begin
          terms[i] = a[i] & b[p - i];
        end
        res[p] = |terms;
      end
      oh_conv = res;
    endfunction

    function automatic logic [BCNT_W-1:0] init_bank_free_cnt(input int unsigned b);
      int unsigned cnt;
      cnt = 0;
      for (int unsigned r = 0; r < BANK_ROWS; r++) begin
        if ((r * REN_BANKS + b) >= INT_ARCH_REGS) cnt = cnt + 1;
      end
      init_bank_free_cnt = BCNT_W'(cnt);
    endfunction

    function automatic logic [BCNT_W-1:0] popcnt_bank_rows(input logic [BANK_ROWS-1:0] v);
      logic [BCNT_W-1:0] s_pair [0:3];
      logic [3:0]        bc     [0:7];
      for (int unsigned c = 0; c < 8; c++) begin
        logic [7:0] bv;
        bv = 8'd0;
        for (int unsigned bi = 0; bi < 8; bi++) begin
          if ((8*c + bi) < BANK_ROWS) bv[bi] = v[8*c + bi];
        end
        bc[c] = popcnt8(bv);
      end
      for (int unsigned p = 0; p < 4; p++) begin
        s_pair[p] = BCNT_W'({1'b0, bc[2*p]} + {1'b0, bc[2*p + 1]});
      end
      popcnt_bank_rows = (s_pair[0] + s_pair[1]) + (s_pair[2] + s_pair[3]);
    endfunction

    // Stage 1 -> Stage 2 pipeline registers (all cleanly reset on rst).
    logic                         ren_s1_valid_q;
    logic [LANES-1:0]             ren_s1_req_q;
    logic [LANES-1:0]             ren_s1_wants_q;
    logic [LANES-1:0]             ren_s1_zero_q;
    logic [LANES-1:0]             ren_s1_mv_q;
    logic [LANES-1:0]             ren_s1_swap_q;
    logic [LANES-1:0]             ren_s1_is_x0_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [LANES-1:0]             ren_s1_is_fp_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]                   ren_s1_wants_cnt_q;
    logic [3:0]                   ren_s1_bank_take_q     [0:REN_BANKS-1];
    logic [REN_ENTRIES-1:0]       ren_s1_alloc_mask_q;
    logic [REN_TAG_W-1:0]         ren_s1_new_tag_q       [0:LANES-1];
    logic [INT_ARCH_W-1:0]        ren_s1_rd_q            [0:LANES-1];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [INT_ARCH_W-1:0]        ren_s1_mv_src_q        [0:LANES-1];
    logic [3:0]                   ren_s1_pfx_wants_q     [0:LANES-1];
    logic [LANES-1:0]             ren_s1_waw_hit_q;
    logic [LANE_IDX_W-1:0]        ren_s1_waw_lane_q      [0:LANES-1];
    logic [INT_ARCH_W-1:0]        ren_s1_waw_arch_q      [0:LANES-1];
    logic [INT_ARCH_W-1:0]        ren_s1_rs_addr_q       [0:3*LANES-1];
    logic [3*LANES-1:0]           ren_s1_rs_is_fp_q;
    logic [3*LANES-1:0]           ren_s1_rs_hit_q;
    logic [LANE_IDX_W-1:0]        ren_s1_rs_lane_q       [0:3*LANES-1];
    logic [1:0]                   ren_s1_rs_kind_q       [0:3*LANES-1];
    /* verilator lint_on UNUSEDSIGNAL */
    logic [INT_ARCH_REGS-1:0]     ren_s1_rd_hit_i_q;
    logic [LANE_IDX_W-1:0]        ren_s1_rd_lane_i_q     [INT_ARCH_REGS];
    logic [REN_ARCH_REGS-1:0]     ren_s1_rd_hit_f_q;
    logic [LANE_IDX_W-1:0]        ren_s1_rd_lane_f_q     [REN_ARCH_REGS];

    // Registered exact free_count + per-bank exact free counts + split recovery popcount.
    logic [REN_TAG_W:0]           free_count_q;
    logic [BCNT_W-1:0]            exact_bank_cnt_q     [0:REN_BANKS-1];
    logic [BCNT_W-1:0]            exact_bank_cnt_rec_c [0:REN_BANKS-1];
    logic [REN_TAG_W:0]           free_count_rec_c;
    logic [3:0]                   c2_add_cnt_c;
    logic [3:0]                   c2_bank_add_c      [0:REN_BANKS-1];
    logic [COMMIT_LANES-1:0]      c2_rel_nodup_c;
    logic                         c2_ext_nodup_c;
    logic [REN_ENTRIES-1:0]       free_rec_base_c;
    logic [REN_ENTRIES-1:0]       free_rec_q_c;

    // Pipelined Commit-Free C1 -> C2 registers (cleanly reset on rst).
    logic [COMMIT_LANES-1:0]      cmt_rel_valid_q;
    logic [COMMIT_LANES-1:0]      cmt_rel_is_fp_q;
    logic [REN_TAG_W-1:0]         cmt_rel_tag_q      [0:COMMIT_LANES-1];

    // Stage 1 combinational signals.
    logic [LANES-1:0]             s1_wants_tag_c, s1_zero_c, s1_mv_c, s1_swap_c, s1_is_x0_c;
    logic [3:0]                   s1_wants_cnt_c;
    logic [3:0]                   s1_pfx_wants_c     [0:LANES-1];
    logic                         s1_any_req_c, s1_group_prefix_c, s1_group_enough_c;
    logic                         s1_can_adv_c, s1_fire_c, s2_fire_c;
    logic [LANES-1:0]             s1_sel_found_c;
    logic [REN_BANK_W-1:0]        s1_sel_bank_c      [0:LANES-1];
    logic [LANE_IDX_W-1:0]        s1_sel_tr_c        [0:LANES-1];
    logic [ROW_W-1:0]             s1_bank_nth_row_c  [0:REN_BANKS-1][0:LANES-1];
    logic [3:0]                   s1_bank_take_c     [0:REN_BANKS-1];
    logic [REN_TAG_W-1:0]         s1_new_tag_c       [0:LANES-1];
    logic [REN_ENTRIES-1:0]       s1_alloc_mask_raw_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [LANES-1:0]             s1_waw_hit_c;
    logic [LANE_IDX_W-1:0]        s1_waw_lane_c      [0:LANES-1];
    logic [INT_ARCH_W-1:0]        s1_waw_arch_c      [0:LANES-1];
    logic [INT_ARCH_W-1:0]        s1_rs_addr_res_c   [0:3*LANES-1];
    logic [REN_TAG_W-1:0]         s2_post_x2_tag_c   [0:LANES-1];
    logic [EFF_GEN_W-1:0]         s2_post_x2_gen_c   [0:LANES-1];
    logic [REN_TAG_W-1:0]         s2_post_e6_tag_c   [0:LANES-1];
    logic [EFF_GEN_W-1:0]         s2_post_e6_gen_c   [0:LANES-1];
    logic [COMMIT_LANES-1:0]      commit_swap_eff_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3*LANES-1:0]           s1_rs_hit_c;
    logic [LANE_IDX_W-1:0]        s1_rs_lane_c       [0:3*LANES-1];
    logic [1:0]                   s1_rs_kind_c       [0:3*LANES-1];
    logic [INT_ARCH_REGS-1:0]     s1_rd_hit_i_c;
    logic [REN_ARCH_REGS-1:0]     s1_rd_hit_f_c;
    logic [LANE_IDX_W-1:0]        s1_rd_lane_i_c     [INT_ARCH_REGS];
    logic [LANE_IDX_W-1:0]        s1_rd_lane_f_c     [REN_ARCH_REGS];

    // Stage 2 & recovery combinational signals.
    logic [REN_TAG_W-1:0]         s2_tag_c           [0:LANES-1];
    logic [EFF_GEN_W-1:0]         alloc_new_gen_i    [0:LANES-1];
    logic [REN_TAG_W-1:0]         mv_tag_s2          [0:LANES-1];
    logic [EFF_GEN_W-1:0]         mv_gen_s2          [0:LANES-1];
    logic [LANES-1:0]             mv_ready_s2;
    logic [REN_TAG_W-1:0]         s2_eff_tag         [0:LANES-1];
    logic [EFF_GEN_W-1:0]         s2_eff_gen         [0:LANES-1];
    logic [COMMIT_LANES-1:0]      cmt_rel_valid_nxt_c;
    logic [REN_TAG_W-1:0]         cmt_old_tag_c      [0:COMMIT_LANES-1];
    logic [EFF_GEN_W-1:0]         cmt_old_gen_c      [0:COMMIT_LANES-1];
    logic [REN_ENTRIES-1:0]       cmt_tag_oh_c       [0:COMMIT_LANES-1];
    logic [COMMIT_LANES-1:0]      cmt_gen_match_c;
    logic [REN_ENTRIES-1:0]       c2_rel_mask_c, c1_cmt_mask_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [JSEQ_W-1:0]            j_tail_pre_alloc_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [REN_JLEN_W-1:0]        rec_squash_cnt_c;
    logic [REN_TAG_W-1:0]         rec_spec_map_c     [INT_ARCH_REGS];
    logic [EFF_GEN_W-1:0]         rec_spec_gen_c     [INT_ARCH_REGS];
    logic [REN_TAG_W-1:0]         rec_spec_map_fp_c  [REN_ARCH_REGS];
    logic [EFF_GEN_W-1:0]         rec_spec_gen_fp_c  [REN_ARCH_REGS];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [REN_ENTRIES-1:0]       rec_free_bits_c, rec_free_no_since_c;
    /* verilator lint_on UNUSEDSIGNAL */

    assign s1_inflight_mask_c = ren_s1_valid_q ? ren_s1_alloc_mask_q : '0;
    assign s2_fire_c          = ren_s1_valid_q && s2_ready_i && !alloc_blocked;
    assign s1_can_adv_c       = !ren_s1_valid_q || s2_ready_i;
    assign free_count         = free_count_q;

    always_comb begin : p1_jfree_calc
      logic [REN_JLEN_W-1:0] j_rem_raw, j_infl;
      j_rem_raw = j_empty_now ? REN_JLEN_W'(REN_ROB) : (REN_JLEN_W'(REN_ROB) - j_len);
      j_infl    = ren_s1_valid_q ? REN_JLEN_W'(ren_s1_wants_cnt_q) : '0;
      journal_free_count = (j_rem_raw > j_infl) ? (j_rem_raw - j_infl) : '0;
    end

    // Recovery-only exact popcount via popcnt(free_rec_base_c | B) =
    // popcnt(free_rec_base_c) + popcnt(B & ~free_rec_base_c) per bank, so BOTH
    // exact_bank_cnt_q[b] and free_count_q run their popcount trees IN PARALLEL
    // with C2 alias checks (eliminating serial C2 -> popcnt_bank_rows path and
    // removing the duplicate 128-bit popcount tree).
    always_comb begin : p1_free_count_rec_comb
      logic [BCNT_W-1:0]  base_bank_cnt_v [0:REN_BANKS-1];
      logic [REN_TAG_W:0] sum_tree        [0:P1_SLICE_P2-1];
      logic [15:0]        rec_add_mask_v;
      logic [3:0]         rec_add_cnt_v;
      logic [4:0]         extra_rec_v;

      for (int unsigned b = 0; b < REN_BANKS; b++) begin
        logic [BANK_ROWS-1:0] base_bvec;
        for (int unsigned r = 0; r < BANK_ROWS; r++) begin
          base_bvec[r] = free_rec_base_c[r * REN_BANKS + b];
        end
        base_bank_cnt_v[b] = popcnt_bank_rows(base_bvec);
      end
      for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
        sum_tree[s] = (s < REN_BANKS) ? (REN_TAG_W+1)'(base_bank_cnt_v[s]) : '0;
      end
      for (int unsigned lvl = 0; lvl < P1_SLICE_LOG; lvl++) begin
        for (int unsigned i = 0; i < (P1_SLICE_P2 >> (lvl + 1)); i++) begin
          sum_tree[i] = sum_tree[2*i] + sum_tree[2*i + 1];
        end
      end

      rec_add_mask_v = 16'd0;
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        logic in_base_v, blocked_c1_v;
        in_base_v    = (int'(cmt_rel_tag_q[k]) < REN_ENTRIES) ? free_rec_base_c[cmt_rel_tag_q[k]] : 1'b1;
        blocked_c1_v = flush_restore &&
                       ((int'(cmt_rel_tag_q[k]) < REN_ENTRIES) ? c1_cmt_mask_c[cmt_rel_tag_q[k]] : 1'b1);
        rec_add_mask_v[k] = c2_rel_nodup_c[k] && !in_base_v && !blocked_c1_v;
      end
      rec_add_mask_v[COMMIT_LANES] = !flush_restore && c2_ext_nodup_c &&
                                     (int'(free_tag) < REN_ENTRIES) && !free_rec_base_c[free_tag];
      rec_add_cnt_v = popcnt16_sat(rec_add_mask_v);
      extra_rec_v   = {1'b0, rec_add_cnt_v} +
                      ((squash_accepted && !flush_restore && ren_s1_valid_q) ? {1'b0, ren_s1_wants_cnt_q} : 5'd0);
      free_count_rec_c = sum_tree[0] + {{(REN_TAG_W+1-5){1'b0}}, extra_rec_v};

      for (int unsigned b = 0; b < REN_BANKS; b++) begin
        logic [15:0] rb_m;
        logic [3:0]  rb_add;
        logic [4:0]  rb_extra;
        rb_m = 16'd0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          rb_m[k] = rec_add_mask_v[k] && (cmt_rel_tag_q[k][REN_BANK_W-1:0] == REN_BANK_W'(b));
        end
        rb_m[COMMIT_LANES] = rec_add_mask_v[COMMIT_LANES] && (free_tag[REN_BANK_W-1:0] == REN_BANK_W'(b));
        rb_add   = popcnt16_sat(rb_m);
        rb_extra = {1'b0, rb_add} +
                   ((squash_accepted && !flush_restore && ren_s1_valid_q) ? {1'b0, ren_s1_bank_take_q[b]} : 5'd0);
        exact_bank_cnt_rec_c[b] = base_bank_cnt_v[b] + BCNT_W'(rb_extra);
      end
    end

    always_ff @(posedge clk) begin : p1_free_count_ff
      if (rst) begin
        free_count_q <= (REN_TAG_W+1)'(REN_ENTRIES - INT_ARCH_REGS);
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          exact_bank_cnt_q[b] <= init_bank_free_cnt(b);
        end
      end else if (alloc_blocked) begin
        free_count_q <= free_count_rec_c;
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          exact_bank_cnt_q[b] <= exact_bank_cnt_rec_c[b];
        end
      end else begin
        free_count_q <= free_count_q -
                        (s1_fire_c ? {{(REN_TAG_W+1-4){1'b0}}, s1_wants_cnt_c} : '0) +
                        {{(REN_TAG_W+1-4){1'b0}}, c2_add_cnt_c};
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          exact_bank_cnt_q[b] <= exact_bank_cnt_q[b] -
                                 (s1_fire_c ? BCNT_W'(s1_bank_take_c[b]) : '0) +
                                 BCNT_W'(c2_bank_add_c[b]);
        end
      end
    end

    // ---- Stage 1A: Fast Parallel Bank-Rank Free-List Allocator ----
    // Wave 20B.2: Static modulo bank interleaving, pre-rotated registered
    // exact_bank_cnt_q[b] decoupling control from free_bits scan, parallel
    // 4-bit nibble one-hot Kogge-Stone prefix (eliminating popcnt8 + serial
    // sat_add4 + c_off_b high-fanout comparators/subtractors), and direct
    // row_oh_b clear reduction (eliminating 128x bit_rank_sat adders/cmps).
    always_comb begin : p1_stage1_alloc
      logic [BANK_ROWS-1:0]    bank_vec     [0:REN_BANKS-1];
      logic [BANK_ROWS-1:0]    row_oh_b     [0:REN_BANKS-1][0:LANES-1];
      logic [3:0]              bank_cnt     [0:REN_BANKS-1];
      logic [REN_BANK_W-1:0]   ptr_bank, ptr_bank_next;
      logic [REN_BANK_W-1:0]   s_bank       [0:P1_SLICE_P2-1];
      logic [3:0]              s_cnt        [0:P1_SLICE_P2-1];
      logic [3:0]              s_off        [0:P1_SLICE_P2-1];
      logic [3:0]              s_left       [0:P1_SLICE_P2-1];
      logic [3:0]              s_ovf        [0:P1_SLICE_P2-1];
      logic [3:0]              s_ps         [0:P1_SLICE_P2-1];
      logic [3:0]              s_ps_nxt     [0:P1_SLICE_P2-1];
      logic [3:0]              s_excl       [0:P1_SLICE_P2];
      logic [3:0]              s_base       [0:P1_SLICE_P2-1];
      logic [3:0]              s_take_tot   [0:P1_SLICE_P2-1];
      logic [LANES-1:0]        bias_hit;
      logic [3:0]              brank        [0:LANES-1];
      logic [15:0]             w_bits_all, fb_bits_all, bad_bank_mask;
      logic [3:0]              fb_total, bad_bank_cnt;

      // 1. Classify lanes and compute prefix wants counts.
      logic seen_swap_s1_v;
      s1_any_req_c      = 1'b0;
      s1_group_prefix_c = 1'b1;
      w_bits_all        = 16'd0;
      bad_bank_mask     = 16'd0;
      seen_swap_s1_v    = 1'b0;
      for (int unsigned k = 0; k < LANES; k++) begin
        logic is_fp_k, elim_k, swap_k;
        is_fp_k          = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
        swap_k           = HAS_SWAP_X2_E6 && alloc_req[k] && !(DUAL_DST_MODE && ((k & 1) != 0)) && swap_x2_e6_i[k];
        s1_swap_c[k]     = swap_k;
        s1_any_req_c     = s1_any_req_c | alloc_req[k];
        if (k > 0 && alloc_req[k] && !alloc_req[k-1]) s1_group_prefix_c = 1'b0;
        s1_is_x0_c[k]    = alloc_req[k] && !swap_k && !is_fp_k && (alloc_rd_eff[k] == '0);
        if (DUAL_DST_MODE && ((k & 1) != 0)) begin
          s1_zero_c[k] = 1'b0;
          s1_mv_c[k]   = 1'b0;
        end else begin
          s1_zero_c[k] = alloc_req[k] && !swap_k && !is_fp_k && (alloc_rd_eff[k] != '0) && alloc_zero_idiom_i[k];
          s1_mv_c[k]   = alloc_req[k] && !swap_k && !is_fp_k && (alloc_rd_eff[k] != '0) && !alloc_zero_idiom_i[k] &&
                         alloc_mv_en_i[k] && !seen_swap_s1_v;
        end
        elim_k            = s1_zero_c[k] || s1_mv_c[k];
        s1_wants_tag_c[k] = alloc_req[k] && !swap_k && (is_fp_k || ((alloc_rd_eff[k] != '0) && !elim_k));
        s1_pfx_wants_c[k] = popcnt16_sat(w_bits_all);
        w_bits_all[k]     = s1_wants_tag_c[k];
        bad_bank_mask[k]  = alloc_bias_en && s1_wants_tag_c[k] && (int'(alloc_bias_bank[k]) >= REN_BANKS);
        seen_swap_s1_v    = seen_swap_s1_v | swap_k;
      end
      s1_wants_cnt_c = popcnt16_sat(w_bits_all);
      bad_bank_cnt   = popcnt16_sat(bad_bank_mask);

      // 2A. Control bank counts directly from registered exact_bank_cnt_q[b] and
      //     ptr_bank (pre-rotated so slice rotation is off the alloc_rd path!).
      ptr_bank = REN_BANK_W'(alloc_ptr >> ROW_W);
      for (int unsigned b = 0; b < REN_BANKS; b++) begin
        bank_cnt[b] = (BCNT_W > 4 && (|exact_bank_cnt_q[b][BCNT_W-1:4]))
                      ? 4'hF : 4'(exact_bank_cnt_q[b]);
      end
      for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
        s_bank[s]     = '0;
        s_cnt[s]      = 4'd0;
        s_off[s]      = 4'd0;
        s_left[s]     = 4'd0;
        s_ovf[s]      = 4'd0;
        s_ps[s]       = 4'd0;
        s_base[s]     = 4'd0;
        s_take_tot[s] = 4'd0;
      end
      for (int unsigned s = 0; s < REN_BANKS; s++) begin
        int unsigned b_sum;
        logic [REN_BANK_W-1:0] b_rot;
        logic [15:0] nmask;
        logic [3:0]  need_s;
        logic [4:0]  diff_s;
        b_sum     = int'(ptr_bank) + s;
        b_rot     = REN_BANK_W'((b_sum >= REN_BANKS) ? (b_sum - REN_BANKS) : b_sum);
        s_bank[s] = b_rot;
        s_cnt[s]  = (int'(b_rot) < REN_BANKS) ? bank_cnt[b_rot] : 4'd0;
        nmask     = 16'd0;
        for (int unsigned k = 0; k < LANES; k++) begin
          nmask[k] = alloc_bias_en && s1_wants_tag_c[k] && (alloc_bias_bank[k] == b_rot);
        end
        need_s    = popcnt16_sat(nmask);
        diff_s    = {1'b0, s_cnt[s]} - {1'b0, need_s};
        s_off[s]  = alloc_bias_en ? (diff_s[4] ? s_cnt[s] : need_s) : 4'd0;
        s_left[s] = alloc_bias_en ? (diff_s[4] ? 4'd0     : diff_s[3:0]) : s_cnt[s];
        s_ovf[s]  = alloc_bias_en ? (diff_s[4] ? (need_s - s_cnt[s]) : 4'd0) : 4'd0;
        s_ps[s]   = s_left[s];
      end

      // 2B. Parallel data path from registered free_bits ONLY: 4-bit nibble
      //     one-hot popcount + Kogge-Stone one-hot prefix (zero XOR adders,
      //     zero 4-bit chunk comparators/subtractors, max fanout <= 10!).
      for (int unsigned b = 0; b < REN_BANKS; b++) begin
        logic [LANES-1:0] c_nib  [0:N_NIB-1];
        logic [3:0]       loc_oh [0:N_NIB-1][0:3];
        logic [LANES-1:0] ks_cur [0:N_NIB_P2-1];
        logic [LANES-1:0] ks_nxt [0:N_NIB_P2-1];
        for (int unsigned r = 0; r < BANK_ROWS; r++) begin
          bank_vec[b][r] = free_bits[r * REN_BANKS + b];
        end
        for (int unsigned g = 0; g < N_NIB; g++) begin
          logic [3:0] nv;
          logic [4:0] cn_v;
          logic v0, v1, v2, v3, n0, n1, n2, n3;
          nv = 4'd0;
          for (int unsigned bi = 0; bi < 4; bi++) begin
            if ((4*g + bi) < BANK_ROWS) nv[bi] = bank_vec[b][4*g + bi];
          end
          v0 = nv[0]; v1 = nv[1]; v2 = nv[2]; v3 = nv[3];
          n0 = ~v0;   n1 = ~v1;   n2 = ~v2;   n3 = ~v3;
          cn_v[0] = n0 & n1 & n2 & n3;
          cn_v[1] = (v0 & n1 & n2 & n3) | (n0 & v1 & n2 & n3) |
                    (n0 & n1 & v2 & n3) | (n0 & n1 & n2 & v3);
          cn_v[2] = (v0 & v1 & n2 & n3) | (v0 & n1 & v2 & n3) |
                    (v0 & n1 & n2 & v3) | (n0 & v1 & v2 & n3) |
                    (n0 & v1 & n2 & v3) | (n0 & n1 & v2 & v3);
          cn_v[3] = (v0 & v1 & v2 & n3) | (v0 & v1 & n2 & v3) |
                    (v0 & n1 & v2 & v3) | (n0 & v1 & v2 & v3);
          cn_v[4] = v0 & v1 & v2 & v3;
          c_nib[g] = '0;
          for (int unsigned cl = 0; cl < LANES; cl++) begin
            if (cl < 5) c_nib[g][cl] = cn_v[cl];
          end

          loc_oh[g][0] = {n0 & n1 & n2 & v3, n0 & n1 & v2, n0 & v1, v0};
          loc_oh[g][1] = {((v0 & n1 & n2) | (n0 & v1 & n2) | (n0 & n1 & v2)) & v3,
                          ((v0 & n1) | (n0 & v1)) & v2,
                          v0 & v1,
                          1'b0};
          loc_oh[g][2] = {((v0 & v1 & n2) | (v0 & n1 & v2) | (n0 & v1 & v2)) & v3,
                          v0 & v1 & v2,
                          1'b0,
                          1'b0};
          loc_oh[g][3] = {v0 & v1 & v2 & v3, 1'b0, 1'b0, 1'b0};
        end
        ks_cur[0] = {{(LANES-1){1'b0}}, 1'b1};
        for (int unsigned g = 1; g < N_NIB_P2; g++) begin
          ks_cur[g] = (g < N_NIB) ? c_nib[g - 1] : {{(LANES-1){1'b0}}, 1'b1};
        end
        for (int unsigned stg = 0; stg < N_NIB_LOG; stg++) begin
          for (int unsigned g = 0; g < N_NIB_P2; g++) begin
            if (g >= (1 << stg)) ks_nxt[g] = oh_conv(ks_cur[g - (1 << stg)], ks_cur[g]);
            else                 ks_nxt[g] = ks_cur[g];
          end
          for (int unsigned g = 0; g < N_NIB_P2; g++) ks_cur[g] = ks_nxt[g];
        end
        for (int unsigned rk = 0; rk < LANES; rk++) begin
          logic [BANK_ROWS-1:0] roh;
          logic [ROW_W-1:0]     renc;
          roh = '0;
          for (int unsigned g = 0; g < N_NIB; g++) begin
            for (int unsigned bi = 0; bi < 4; bi++) begin
              if ((4*g + bi) < BANK_ROWS) begin
                logic [3:0] hterms;
                hterms = 4'd0;
                for (int unsigned lr = 0; lr <= bi; lr++) begin
                  if (lr <= rk) hterms[lr] = ks_cur[g][rk - lr] & loc_oh[g][lr][bi];
                end
                roh[4*g + bi] = |hterms;
              end
            end
          end
          row_oh_b[b][rk] = roh;
          for (int unsigned bit_i = 0; bit_i < ROW_W; bit_i++) begin
            logic [BANK_ROWS-1:0] bmask_i;
            bmask_i = '0;
            for (int unsigned r = 0; r < BANK_ROWS; r++) begin
              if (((r >> bit_i) & 1) != 0) bmask_i[r] = roh[r];
            end
            renc[bit_i] = |bmask_i;
          end
          s1_bank_nth_row_c[b][rk] = renc;
        end
      end

      s1_group_enough_c = ({{(REN_TAG_W+1-4){1'b0}}, s1_wants_cnt_c} <= free_count_q) &&
                          (REN_JLEN_W'(s1_wants_cnt_c) <= journal_free_count);
      s1_fire_c = s1_fire_i && !alloc_blocked && s1_can_adv_c &&
                  s1_any_req_c && s1_group_prefix_c && s1_group_enough_c;

      // 4. 2-level Kogge-Stone over slices + parallel fb_total from s_ovf!
      for (int unsigned stg = 0; stg < P1_SLICE_LOG; stg++) begin
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
          if (s >= (1 << stg)) s_ps_nxt[s] = sat_add4(s_ps[s], s_ps[s - (1 << stg)]);
          else                 s_ps_nxt[s] = s_ps[s];
        end
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) s_ps[s] = s_ps_nxt[s];
      end
      s_excl[0] = 4'd0;
      for (int unsigned s = 0; s < P1_SLICE_P2; s++) s_excl[s+1] = s_ps[s];
      for (int unsigned s = 0; s < REN_BANKS; s++)   s_base[s]   = s_off[s] - s_excl[s];

      begin : b_fb_tot_tree
        logic [3:0] ovf_tree [0:P1_SLICE_P2-1];
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) ovf_tree[s] = s_ovf[s];
        for (int unsigned lvl = 0; lvl < P1_SLICE_LOG; lvl++) begin
          for (int unsigned i = 0; i < (P1_SLICE_P2 >> (lvl + 1)); i++) begin
            ovf_tree[i] = sat_add4(ovf_tree[2*i], ovf_tree[2*i + 1]);
          end
        end
        fb_total = alloc_bias_en ? sat_add4(ovf_tree[0], bad_bank_cnt) : s1_wants_cnt_c;
      end

      // 5. Per-lane bias hit & fallback -> final Stage-1 tag mux into s1_new_tag_c[k].
      fb_bits_all = 16'd0;
      for (int unsigned k = 0; k < LANES; k++) begin
        logic [15:0] bmask;
        logic [REN_BANK_W-1:0] bk;
        bk    = alloc_bias_bank[k];
        bmask = 16'd0;
        for (int unsigned j = 0; j < k; j++) begin
          bmask[j] = s1_wants_tag_c[j] && (alloc_bias_bank[j] == bk);
        end
        brank[k]       = popcnt16_sat(bmask);
        bias_hit[k]    = alloc_bias_en && s1_wants_tag_c[k] && (int'(bk) < REN_BANKS) &&
                         (brank[k] < bank_cnt[bk]);
        fb_bits_all[k] = s1_wants_tag_c[k] && !bias_hit[k];
      end

      for (int unsigned k = 0; k < LANES; k++) begin
        logic [15:0] fmask;
        logic [3:0] fb_rank, fb_tr, sel_tr;
        logic [REN_BANK_W-1:0] fb_bank;
        logic [ROW_W-1:0] sel_row_s1;
        logic fb_found;
        fmask = 16'd0;
        for (int unsigned j = 0; j < k; j++) fmask[j] = fb_bits_all[j];
        fb_rank  = popcnt16_sat(fmask);
        fb_found = 1'b0;
        fb_bank  = '0;
        fb_tr    = 4'd0;
        for (int unsigned s = 0; s < REN_BANKS; s++) begin
          logic shit;
          logic [3:0] sum_s;
          shit  = (s_excl[s] <= fb_rank) && (fb_rank < s_excl[s+1]);
          sum_s = fb_rank + s_base[s];
          if (shit) begin
            fb_found = 1'b1;
            fb_bank  = fb_bank | s_bank[s];
            fb_tr    = fb_tr   | sum_s;
          end
        end
        sel_row_s1        = '0;
        sel_tr            = bias_hit[k] ? brank[k] : fb_tr;
        s1_sel_found_c[k] = bias_hit[k] ? 1'b1 : fb_found;
        s1_sel_bank_c[k]  = bias_hit[k] ? alloc_bias_bank[k] : fb_bank;
        s1_sel_tr_c[k]    = (int'(sel_tr) < LANES) ? sel_tr[LANE_IDX_W-1:0] : '0;
        if (s1_sel_found_c[k] && (int'(s1_sel_bank_c[k]) < REN_BANKS)) begin
          sel_row_s1 = s1_bank_nth_row_c[s1_sel_bank_c[k]][s1_sel_tr_c[k]];
          if ((REN_BANKS & (REN_BANKS - 1)) == 0) begin
            s1_new_tag_c[k] = {sel_row_s1, s1_sel_bank_c[k]};
          end else begin
            s1_new_tag_c[k] = REN_TAG_W'(int'(sel_row_s1) * REN_BANKS + int'(s1_sel_bank_c[k]));
          end
        end else begin
          s1_new_tag_c[k] = '0;
        end
      end

      // 6. Direct s_take_tot + late-gating row_oh_b clear (zero 128x bit_rank_sat adders/cmps!).
      for (int unsigned s = 0; s < REN_BANKS; s++) begin
        logic [4:0] fb_sub_lo;
        fb_sub_lo = {1'b0, fb_total} - {1'b0, s_excl[s]};
        if (fb_sub_lo[4] || (fb_sub_lo[3:0] == 4'd0)) s_take_tot[s] = s_off[s];
        else if (fb_total >= s_excl[s+1])             s_take_tot[s] = s_cnt[s];
        else                                          s_take_tot[s] = s_off[s] + fb_sub_lo[3:0];
      end
      s1_alloc_mask_raw_c = '0;
      for (int unsigned b = 0; b < REN_BANKS; b++) begin
        logic [P1_SLICE_LOG-1:0] s_idx;
        logic [LANES-1:0]        take_gt;
        s_idx = (int'(b) >= int'(ptr_bank)) ? P1_SLICE_LOG'(int'(b) - int'(ptr_bank))
                                            : P1_SLICE_LOG'(int'(b) + REN_BANKS - int'(ptr_bank));
        s1_bank_take_c[b] = s_take_tot[s_idx];
        for (int unsigned rk = 0; rk < LANES; rk++) begin
          take_gt[rk] = (4'(rk) < s1_bank_take_c[b]);
        end
        for (int unsigned r = 0; r < BANK_ROWS; r++) begin
          logic [LANES-1:0] clr_terms;
          for (int unsigned rk = 0; rk < LANES; rk++) begin
            clr_terms[rk] = take_gt[rk] & row_oh_b[b][rk][r];
          end
          s1_alloc_mask_raw_c[r * REN_BANKS + b] = |clr_terms;
        end
      end

      ptr_bank_next = (int'(ptr_bank) == REN_BANKS - 1) ? '0 : (ptr_bank + REN_BANK_W'(1));
      alloc_ptr_q   = s1_fire_c ? {ptr_bank_next, {ROW_W{1'b0}}} : alloc_ptr;
    end

    // ---- Stage 1B: Parallel Intra-Group RAW / WAW / Arch-Reg Winner Matrix ----
    always_comb begin : p1_stage1_deps
      // WAW matrix (for alloc_old_tag/gen in Stage 2 when EMIT_ALLOC_OLD=1).
      for (int unsigned k = 0; k < LANES; k++) begin
        logic k_fp;
        k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
        s1_waw_hit_c[k]  = 1'b0;
        s1_waw_lane_c[k] = '0;
        s1_waw_arch_c[k] = alloc_rd_eff[k];
        if (EMIT_ALLOC_OLD) begin
          for (int unsigned j = 0; j < k; j++) begin
            logic j_fp;
            j_fp = (DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : alloc_is_fp[j];
            if ((s1_wants_tag_c[j] ||
                 (!(DUAL_DST_MODE && ((j & 1) != 0)) && !j_fp && (s1_zero_c[j] || s1_mv_c[j]))) &&
                (alloc_rd_eff[j] == alloc_rd_eff[k]) && (j_fp == k_fp)) begin
              s1_waw_hit_c[k]  = 1'b1;
              s1_waw_lane_c[k] = LANE_IDX_W'(j);
            end
          end
        end
      end
      // Source RAW matrix (3*LANES sources vs older lanes j < s/3; prune tied-0 odd slots & int x0).
      for (int unsigned s = 0; s < 3*LANES; s++) begin
        s1_rs_addr_res_c[s] = rs_addr_eff[s];
        s1_rs_hit_c[s]      = 1'b0;
        s1_rs_lane_c[s]     = '0;
        s1_rs_kind_c[s]     = 2'd0;
        if (!(DUAL_DST_MODE && (((s / 3) & 1) != 0)) &&
            (rs_is_fp[s] || (rs_addr_eff[s] != '0))) begin
          for (int unsigned j = 0; j < s/3; j++) begin
            if (s1_wants_tag_c[j] && (alloc_rd_eff[j] == rs_addr_eff[s]) &&
                (((DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : alloc_is_fp[j]) == rs_is_fp[s])) begin
              s1_rs_hit_c[s]  = 1'b1;
              s1_rs_lane_c[s] = LANE_IDX_W'(j);
              s1_rs_kind_c[s] = 2'd0;
            end else if (!(DUAL_DST_MODE && ((j & 1) != 0)) && s1_zero_c[j] &&
                         (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
              s1_rs_hit_c[s]  = 1'b1;
              s1_rs_lane_c[s] = LANE_IDX_W'(j);
              s1_rs_kind_c[s] = 2'd1;
            end else if (!(DUAL_DST_MODE && ((j & 1) != 0)) && s1_mv_c[j] &&
                         (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
              s1_rs_hit_c[s]  = 1'b1;
              s1_rs_lane_c[s] = LANE_IDX_W'(j);
              s1_rs_kind_c[s] = 2'd2;
            end
          end
        end
      end
      // W4 v3.1 Phase 4B: Symbolic intra-bundle x2 <-> e6 provenance override.
      begin : b_p1_s1_swap_prov
        logic                  pa_hit, pb_hit, th;
        logic [INT_ARCH_W-1:0] pa_arch, pb_arch, ta_i;
        logic [LANE_IDX_W-1:0] pa_lane, pb_lane, tl;
        logic [1:0]            pa_kind, pb_kind, tk;
        logic                  k_fp;
        pa_hit  = 1'b0; pa_arch = SWAP_REG_A; pa_lane = '0; pa_kind = 2'd0;
        pb_hit  = 1'b0; pb_arch = SWAP_REG_B; pb_lane = '0; pb_kind = 2'd0;
        th      = 1'b0; ta_i    = '0;         tl      = '0; tk      = 2'd0;
        k_fp    = 1'b0;
        if (HAS_SWAP_X2_E6 && (|s1_swap_c)) begin
          for (int unsigned k = 0; k < LANES; k++) begin
            k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
            if (EMIT_ALLOC_OLD && !k_fp) begin
              if (alloc_rd_eff[k] == SWAP_REG_A) begin
                s1_waw_hit_c[k]  = pa_hit;
                s1_waw_lane_c[k] = pa_lane;
                s1_waw_arch_c[k] = pa_arch;
              end else if (alloc_rd_eff[k] == SWAP_REG_B) begin
                s1_waw_hit_c[k]  = pb_hit;
                s1_waw_lane_c[k] = pb_lane;
                s1_waw_arch_c[k] = pb_arch;
              end
            end
            if (!(DUAL_DST_MODE && ((k & 1) != 0))) begin
              for (int unsigned sub = 0; sub < 3; sub++) begin
                if (!rs_is_fp[3 * k + sub]) begin
                  if (rs_addr_eff[3 * k + sub] == SWAP_REG_A) begin
                    s1_rs_addr_res_c[3 * k + sub] = pa_arch;
                    s1_rs_hit_c[3 * k + sub]      = pa_hit;
                    s1_rs_lane_c[3 * k + sub]     = pa_lane;
                    s1_rs_kind_c[3 * k + sub]     = pa_kind;
                  end else if (rs_addr_eff[3 * k + sub] == SWAP_REG_B) begin
                    s1_rs_addr_res_c[3 * k + sub] = pb_arch;
                    s1_rs_hit_c[3 * k + sub]      = pb_hit;
                    s1_rs_lane_c[3 * k + sub]     = pb_lane;
                    s1_rs_kind_c[3 * k + sub]     = pb_kind;
                  end
                end
              end
            end
            if (s1_swap_c[k]) begin
              th = pa_hit; ta_i = pa_arch; tl = pa_lane; tk = pa_kind;
              pa_hit = pb_hit; pa_arch = pb_arch; pa_lane = pb_lane; pa_kind = pb_kind;
              pb_hit = th;     pb_arch = ta_i;    pb_lane = tl;      pb_kind = tk;
            end else if (!k_fp && (s1_wants_tag_c[k] || s1_zero_c[k] || s1_mv_c[k])) begin
              if (alloc_rd_eff[k] == SWAP_REG_A) begin
                pa_hit  = 1'b1;
                pa_lane = LANE_IDX_W'(k);
                pa_kind = s1_zero_c[k] ? 2'd1 : (s1_mv_c[k] ? 2'd2 : 2'd0);
              end else if (alloc_rd_eff[k] == SWAP_REG_B) begin
                pb_hit  = 1'b1;
                pb_lane = LANE_IDX_W'(k);
                pb_kind = s1_zero_c[k] ? 2'd1 : (s1_mv_c[k] ? 2'd2 : 2'd0);
              end
            end
          end
        end
      end
      // Arch-reg youngest-writer winner per register (int: 0..INT_ARCH_REGS-1, fp: 0..31).
      for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
        s1_rd_hit_i_c[a]  = 1'b0;
        s1_rd_lane_i_c[a] = '0;
        for (int unsigned k = 0; k < LANES; k++) begin
          if ((a != 0) && (s1_wants_tag_c[k] || s1_zero_c[k] || s1_mv_c[k]) &&
              !((DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k]) &&
              (alloc_rd_eff[k] == INT_ARCH_W'(a))) begin
            s1_rd_hit_i_c[a]  = 1'b1;
            s1_rd_lane_i_c[a] = LANE_IDX_W'(k);
          end
        end
      end
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        s1_rd_hit_f_c[a]  = 1'b0;
        s1_rd_lane_f_c[a] = '0;
        for (int unsigned k = 0; k < LANES; k++) begin
          if (!(DUAL_DST_MODE && ((k & 1) != 0)) &&
              s1_wants_tag_c[k] && alloc_is_fp[k] && (alloc_rd[k] == 5'(a))) begin
            s1_rd_hit_f_c[a]  = 1'b1;
            s1_rd_lane_f_c[a] = LANE_IDX_W'(k);
          end
        end
      end
    end

    // ---- Stage 1 -> Stage 2 Pipeline Registers ----
    always_ff @(posedge clk) begin : ren_s1_ff
      if (rst) begin
        ren_s1_valid_q      <= 1'b0;
        ren_s1_req_q        <= '0;
        ren_s1_wants_q      <= '0;
        ren_s1_zero_q       <= '0;
        ren_s1_mv_q         <= '0;
        ren_s1_swap_q       <= '0;
        ren_s1_is_x0_q      <= '0;
        ren_s1_is_fp_q      <= '0;
        ren_s1_wants_cnt_q  <= 4'd0;
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          ren_s1_bank_take_q[b] <= 4'd0;
        end
        ren_s1_alloc_mask_q <= '0;
        ren_s1_waw_hit_q    <= '0;
        ren_s1_rs_is_fp_q   <= '0;
        ren_s1_rs_hit_q     <= '0;
        ren_s1_rd_hit_i_q   <= '0;
        ren_s1_rd_hit_f_q   <= '0;
        for (int unsigned k = 0; k < LANES; k++) begin
          ren_s1_new_tag_q[k]   <= '0;
          ren_s1_rd_q[k]        <= '0;
          ren_s1_mv_src_q[k]    <= '0;
          ren_s1_pfx_wants_q[k] <= 4'd0;
          ren_s1_waw_lane_q[k]  <= '0;
          ren_s1_waw_arch_q[k]  <= '0;
        end
        for (int unsigned s = 0; s < 3*LANES; s++) begin
          ren_s1_rs_addr_q[s] <= '0;
          ren_s1_rs_lane_q[s] <= '0;
          ren_s1_rs_kind_q[s] <= 2'd0;
        end
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          ren_s1_rd_lane_i_q[a] <= '0;
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          ren_s1_rd_lane_f_q[a] <= '0;
        end
      end else if (alloc_blocked) begin
        ren_s1_valid_q <= 1'b0;
      end else if (s1_can_adv_c) begin
        ren_s1_valid_q <= s1_fire_c;
        if (s1_fire_c) begin
          ren_s1_wants_q      <= s1_wants_tag_c;
          ren_s1_zero_q       <= s1_zero_c;
          ren_s1_mv_q         <= s1_mv_c;
          ren_s1_swap_q       <= s1_swap_c;
          ren_s1_is_x0_q      <= s1_is_x0_c;
          ren_s1_wants_cnt_q  <= s1_wants_cnt_c;
          for (int unsigned b = 0; b < REN_BANKS; b++) begin
            ren_s1_bank_take_q[b] <= s1_bank_take_c[b];
          end
          ren_s1_alloc_mask_q <= s1_alloc_mask_raw_c;
          ren_s1_waw_hit_q    <= EMIT_ALLOC_OLD ? s1_waw_hit_c : '0;
          ren_s1_rs_hit_q     <= s1_rs_hit_c;
          ren_s1_rd_hit_i_q   <= s1_rd_hit_i_c;
          ren_s1_rd_hit_f_q   <= s1_rd_hit_f_c;
          for (int unsigned k = 0; k < LANES; k++) begin
            ren_s1_req_q[k]       <= alloc_req[k];
            ren_s1_is_fp_q[k]     <= (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
            ren_s1_new_tag_q[k]   <= s1_new_tag_c[k];
            ren_s1_rd_q[k]        <= alloc_rd_eff[k];
            ren_s1_mv_src_q[k]    <= (DUAL_DST_MODE && ((k & 1) != 0)) ? '0 : mv_src_eff[k];
            ren_s1_pfx_wants_q[k] <= s1_pfx_wants_c[k];
            ren_s1_waw_lane_q[k]  <= EMIT_ALLOC_OLD ? s1_waw_lane_c[k] : '0;
            ren_s1_waw_arch_q[k]  <= EMIT_ALLOC_OLD ? s1_waw_arch_c[k] : '0;
          end
          for (int unsigned s = 0; s < 3*LANES; s++) begin
            if (DUAL_DST_MODE && (((s / 3) & 1) != 0)) begin
              ren_s1_rs_addr_q[s]  <= '0;
              ren_s1_rs_is_fp_q[s] <= 1'b0;
              ren_s1_rs_lane_q[s]  <= '0;
              ren_s1_rs_kind_q[s]  <= 2'd0;
            end else begin
              ren_s1_rs_addr_q[s]  <= s1_rs_addr_res_c[s];
              ren_s1_rs_is_fp_q[s] <= rs_is_fp[s];
              ren_s1_rs_lane_q[s]  <= s1_rs_lane_c[s];
              ren_s1_rs_kind_q[s]  <= s1_rs_kind_c[s];
            end
          end
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            ren_s1_rd_lane_i_q[a] <= s1_rd_lane_i_c[a];
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            ren_s1_rd_lane_f_q[a] <= s1_rd_lane_f_c[a];
          end
        end
      end
    end

    // ---- Stage 2A: Lane Outputs, Tag Lookup, Generations, Move-Elim, & Source RAT ----
    always_comb begin : p1_stage2_outputs
      for (int unsigned k = 0; k < LANES; k++) begin
        s2_tag_c[k]        = ren_s1_new_tag_q[k];
        alloc_accepted[k]  = ren_s1_valid_q && ren_s1_req_q[k] && !alloc_blocked;
        alloc_new_valid[k] = ren_s1_valid_q && ren_s1_wants_q[k] && !alloc_blocked;
        alloc_is_x0[k]     = ren_s1_valid_q && ren_s1_is_x0_q[k] && !alloc_blocked;
        alloc_squashed[k]  = ren_s1_valid_q && ren_s1_req_q[k] && alloc_blocked;
        alloc_exhausted[k] = alloc_req[k] && s1_group_prefix_c && !alloc_blocked &&
                             (s1_wants_cnt_c != 4'd0) && !s1_group_enough_c;
        alloc_new_tag[k]   = s2_tag_c[k];
        alloc_new_gen_i[k] = gen_next_c[s2_tag_c[k]];
        alloc_new_gen[k]   = zext_gen(alloc_new_gen_i[k]);

        if (DUAL_DST_MODE && ((k & 1) != 0)) begin
          mv_tag_s2[k]   = '0;
          mv_gen_s2[k]   = '0;
          mv_ready_s2[k] = 1'b1;
          s2_eff_tag[k]  = s2_tag_c[k];
          s2_eff_gen[k]  = alloc_new_gen_i[k];
        end else begin
          logic [REN_TAG_W-1:0] mt_v;
          logic [EFF_GEN_W-1:0] mg_v;
          mt_v = spec_map[ren_s1_mv_src_q[k]];
          mg_v = spec_gen[ren_s1_mv_src_q[k]];
          if ((mt_v == '0) || !gen_valid[mt_v]) begin
            mv_tag_s2[k]   = '0;
            mv_gen_s2[k]   = '0;
            mv_ready_s2[k] = 1'b1;
          end else begin
            mv_tag_s2[k]   = mt_v;
            mv_gen_s2[k]   = mg_v;
            mv_ready_s2[k] = wb_done[mt_v];
          end
          s2_eff_tag[k] = ren_s1_zero_q[k] ? '0 : (ren_s1_mv_q[k] ? mv_tag_s2[k] : s2_tag_c[k]);
          s2_eff_gen[k] = ren_s1_zero_q[k] ? '0 : (ren_s1_mv_q[k] ? mv_gen_s2[k] : alloc_new_gen_i[k]);
        end
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        if (EMIT_ALLOC_OLD) begin
          alloc_old_valid[k] = alloc_new_valid[k];
          alloc_old_tag[k]   = ren_s1_waw_hit_q[k]
              ? s2_eff_tag[ren_s1_waw_lane_q[k]]
              : (ren_s1_is_fp_q[k] ? spec_map_fp[ren_s1_rd_q[k][4:0]] : spec_map[ren_s1_waw_arch_q[k]]);
          alloc_old_gen[k]   = zext_gen(ren_s1_waw_hit_q[k]
              ? s2_eff_gen[ren_s1_waw_lane_q[k]]
              : (ren_s1_is_fp_q[k] ? spec_gen_fp[ren_s1_rd_q[k][4:0]] : spec_gen[ren_s1_waw_arch_q[k]]));
        end else begin
          alloc_old_valid[k] = 1'b0;
          alloc_old_tag[k]   = '0;
          alloc_old_gen[k]   = '0;
        end
      end
      for (int unsigned s = 0; s < 3*LANES; s++) begin
        if (DUAL_DST_MODE && (((s / 3) & 1) != 0)) begin
          rs_tag[s]    = '0;
          rs_gen[s]    = '0;
          rs_bypass[s] = 1'b0;
          rs_is_x0[s]  = 1'b1;
          rs_ready[s]  = 1'b1;
        end else begin
          logic [REN_TAG_W-1:0] b_t, e_t;
          logic [EFF_GEN_W-1:0] b_g, e_g;
          logic s_hit, b_wbd, eff_rdy;
          b_t   = ren_s1_rs_is_fp_q[s] ? spec_map_fp[ren_s1_rs_addr_q[s][4:0]] : spec_map[ren_s1_rs_addr_q[s]];
          b_g   = ren_s1_rs_is_fp_q[s] ? spec_gen_fp[ren_s1_rs_addr_q[s][4:0]] : spec_gen[ren_s1_rs_addr_q[s]];
          b_wbd = wb_done[b_t];
          s_hit = ren_s1_valid_q && !alloc_blocked && ren_s1_rs_hit_q[s];
          e_t   = s2_eff_tag[ren_s1_rs_lane_q[s]];
          e_g   = s2_eff_gen[ren_s1_rs_lane_q[s]];
          rs_tag[s]    = s_hit ? e_t : b_t;
          rs_gen[s]    = zext_gen(s_hit ? e_g : b_g);
          rs_bypass[s] = s_hit && (ren_s1_rs_kind_q[s] == 2'd0);
          rs_is_x0[s]  = !ren_s1_rs_is_fp_q[s] && ((ren_s1_rs_addr_q[s] == '0) || (!rs_bypass[s] && (rs_tag[s] == '0)));
          if (s_hit) begin
            case (ren_s1_rs_kind_q[s])
              2'd0:    eff_rdy = 1'b0;
              2'd1:    eff_rdy = 1'b1;
              default: eff_rdy = mv_ready_s2[ren_s1_rs_lane_q[s]];
            endcase
          end else begin
            eff_rdy = b_wbd;
          end
          rs_ready[s]  = rs_is_x0[s] || eff_rdy;
          if (rs_is_x0[s]) begin
            rs_tag[s] = '0;
            rs_gen[s] = '0;
          end
        end
      end
      // W4 v3.1 Phase 4B: Sequential Stage-2 trajectory for swapped pair (x2, e6).
      begin : b_p1_s2_swap_seq
        logic [REN_TAG_W-1:0] ca_t, cb_t, tmp_st;
        logic [EFF_GEN_W-1:0] ca_g, cb_g, tmp_sg;
        logic                 k_fp;
        ca_t   = spec_map[SWAP_REG_A]; ca_g   = spec_gen[SWAP_REG_A];
        cb_t   = spec_map[SWAP_REG_B]; cb_g   = spec_gen[SWAP_REG_B];
        tmp_st = '0;                   tmp_sg = '0;
        k_fp   = 1'b0;
        for (int unsigned k = 0; k < LANES; k++) begin
          k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : ren_s1_is_fp_q[k];
          if (HAS_SWAP_X2_E6 && ren_s1_swap_q[k]) begin
            tmp_st = ca_t; tmp_sg = ca_g;
            ca_t   = cb_t; ca_g   = cb_g;
            cb_t   = tmp_st; cb_g = tmp_sg;
          end else if (HAS_SWAP_X2_E6 && !k_fp &&
                       (ren_s1_wants_q[k] || ren_s1_zero_q[k] || ren_s1_mv_q[k])) begin
            if (ren_s1_rd_q[k] == SWAP_REG_A) begin
              ca_t = s2_eff_tag[k]; ca_g = s2_eff_gen[k];
            end else if (ren_s1_rd_q[k] == SWAP_REG_B) begin
              cb_t = s2_eff_tag[k]; cb_g = s2_eff_gen[k];
            end
          end
          s2_post_x2_tag_c[k] = ca_t; s2_post_x2_gen_c[k] = ca_g;
          s2_post_e6_tag_c[k] = cb_t; s2_post_e6_gen_c[k] = cb_g;
        end
      end
    end

    // ---- Stage C1/C2: Pipelined Commit-Free (O(log COMMIT_LANES) map update + C2 alias release) ----
    always_comb begin : p1_commit_c1_c2
      logic [REN_ENTRIES-1:0] rtree [0:CL_P2-1];
      logic [REN_ENTRIES-1:0] ctree [0:CL_P2-1];
      // Stage C1: commit acceptance, O(log COMMIT_LANES) cmt_old_tag, and cmt_map_q update.
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        logic [CL_P2-1:0] ohit;
        logic [IMAP_W-1:0] otree [0:CL_P2-1];
        logic [REN_TAG_W-1:0] bt;
        logic [EFF_GEN_W-1:0] bg;
        logic k_is_fp;
        k_is_fp              = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
        commit_swap_eff_c[k] = HAS_SWAP_X2_E6 && !(DUAL_DST_MODE && ((k & 1) != 0)) && commit_swap_x2_e6_i[k];
        commit_x0_dropped[k] = commit_valid[k] && !commit_swap_eff_c[k] && (commit_rd_eff[k] == '0) && !k_is_fp;
        commit_accepted[k]   = commit_valid[k] && !commit_swap_eff_c[k] && ((commit_rd_eff[k] != '0) || k_is_fp);
        cmt_tag_oh_c[k]      = (int'(commit_tag[k]) < REN_ENTRIES)
                               ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << commit_tag[k]) : '0;
        cmt_gen_match_c[k]   = (int'(commit_tag[k]) < REN_ENTRIES) &&
                               gen_eq_ext(commit_gen[k], gen[commit_tag[k]]);
        bt = k_is_fp ? cmt_map_fp[commit_rd[k]] : cmt_map[commit_rd_eff[k]];
        bg = k_is_fp ? cmt_gen_fp[commit_rd[k]] : cmt_gen[commit_rd_eff[k]];
        ohit = '0;
        for (int unsigned i = 0; i < CL_P2; i++) otree[i] = '0;
        for (int unsigned j = 0; j < k; j++) begin
          logic j_is_fp;
          j_is_fp = (DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : commit_is_fp[j];
          if (commit_accepted[j] && (commit_rd_eff[j] == commit_rd_eff[k]) && (j_is_fp == k_is_fp)) begin
            ohit[j]  = 1'b1;
            otree[j] = {commit_gen[j][EFF_GEN_W-1:0], commit_tag[j]};
          end
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
            otree[i] = ohit[2*i + 1] ? otree[2*i + 1] : otree[2*i];
            ohit[i]  = ohit[2*i + 1] | ohit[2*i];
          end
        end
        {cmt_old_gen_c[k], cmt_old_tag_c[k]} = ohit[0] ? otree[0] : {bg, bt};
        cmt_rel_valid_nxt_c[k] = commit_accepted[k] && (cmt_old_tag_c[k] != '0) &&
                                 ((cmt_old_tag_c[k] != commit_tag[k]) || !gen_eq_ext(commit_gen[k], cmt_old_gen_c[k]));
      end
      for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
        logic [CL_P2-1:0] hi;
        logic [IMAP_W-1:0] ti [0:CL_P2-1];
        hi = '0;
        for (int unsigned i = 0; i < CL_P2; i++) ti[i] = '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic k_is_fp;
          k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
          if (commit_accepted[k] && !k_is_fp && (commit_rd_eff[k] == INT_ARCH_W'(a))) begin
            hi[k] = 1'b1;
            ti[k] = {commit_gen[k][EFF_GEN_W-1:0], commit_tag[k]};
          end
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
            ti[i] = hi[2*i + 1] ? ti[2*i + 1] : ti[2*i];
            hi[i] = hi[2*i + 1] | hi[2*i];
          end
        end
        {cmt_gen_q[a], cmt_map_q[a]} = hi[0] ? ti[0] : {cmt_gen[a], cmt_map[a]};
      end
      begin : b_p1_cmt_swap_seq
        logic [REN_TAG_W-1:0] cur_c2_t, cur_c38_t, tmp_ct;
        logic [EFF_GEN_W-1:0] cur_c2_g, cur_c38_g, tmp_cg;
        logic                 k_is_fp;
        cur_c2_t  = cmt_map[SWAP_REG_A]; cur_c2_g  = cmt_gen[SWAP_REG_A];
        cur_c38_t = cmt_map[SWAP_REG_B]; cur_c38_g = cmt_gen[SWAP_REG_B];
        tmp_ct    = '0;                  tmp_cg    = '0;
        k_is_fp   = 1'b0;
        if (HAS_SWAP_X2_E6 && (|commit_swap_eff_c)) begin
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
            if (commit_swap_eff_c[k]) begin
              tmp_ct    = cur_c2_t;  tmp_cg    = cur_c2_g;
              cur_c2_t  = cur_c38_t; cur_c2_g  = cur_c38_g;
              cur_c38_t = tmp_ct;    cur_c38_g = tmp_cg;
            end else if (commit_accepted[k] && !k_is_fp) begin
              if (commit_rd_eff[k] == SWAP_REG_A) begin
                cmt_old_tag_c[k]       = cur_c2_t;
                cmt_old_gen_c[k]       = cur_c2_g;
                cmt_rel_valid_nxt_c[k] = (cur_c2_t != '0) &&
                                         ((cur_c2_t != commit_tag[k]) || !gen_eq_ext(commit_gen[k], cur_c2_g));
                cur_c2_t               = commit_tag[k];
                cur_c2_g               = commit_gen[k][EFF_GEN_W-1:0];
              end else if (commit_rd_eff[k] == SWAP_REG_B) begin
                cmt_old_tag_c[k]       = cur_c38_t;
                cmt_old_gen_c[k]       = cur_c38_g;
                cmt_rel_valid_nxt_c[k] = (cur_c38_t != '0) &&
                                         ((cur_c38_t != commit_tag[k]) || !gen_eq_ext(commit_gen[k], cur_c38_g));
                cur_c38_t              = commit_tag[k];
                cur_c38_g              = commit_gen[k][EFF_GEN_W-1:0];
              end
            end
          end
          cmt_map_q[SWAP_REG_A] = cur_c2_t;  cmt_gen_q[SWAP_REG_A] = cur_c2_g;
          cmt_map_q[SWAP_REG_B] = cur_c38_t; cmt_gen_q[SWAP_REG_B] = cur_c38_g;
        end
      end
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        logic [CL_P2-1:0] hf;
        logic [IMAP_W-1:0] tf [0:CL_P2-1];
        hf = '0;
        for (int unsigned i = 0; i < CL_P2; i++) tf[i] = '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic k_is_fp;
          k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
          if (commit_accepted[k] && k_is_fp && (commit_rd[k] == 5'(a))) begin
            hf[k] = 1'b1;
            tf[k] = {commit_gen[k][EFF_GEN_W-1:0], commit_tag[k]};
          end
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
            tf[i] = hf[2*i + 1] ? tf[2*i + 1] : tf[2*i];
            hf[i] = hf[2*i + 1] | hf[2*i];
          end
        end
        {cmt_gen_fp_q[a], cmt_map_fp_q[a]} = hf[0] ? tf[0] : {cmt_gen_fp[a], cmt_map_fp[a]};
      end

      // Stage C2: balanced parallel alias-check registered cmt_rel_tag_q against cmt_map[1..INT_ARCH_REGS-1].
      begin : b_c2_rel
        logic [COMMIT_LANES-1:0] rel_fire_vec;
        logic [COMMIT_LANES-1:0] ext_dup_vec;
        logic [15:0] add_mask_v;
        logic        ext_dup_v;
        rel_fire_vec = '0;
        ext_dup_vec  = '0;
        add_mask_v   = 16'd0;
        for (int unsigned i = 0; i < CL_P2; i++) begin
          rtree[i] = '0;
          ctree[i] = '0;
        end
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic [INT_ARCH_REGS-1:1] alias_hit_v;
          logic [COMMIT_LANES-1:0]  dup_prev_vec;
          logic still_aliased_v, rel_fire_v, dup_prev_v;
          alias_hit_v = '0;
          for (int unsigned a = 1; a < INT_ARCH_REGS; a++) begin
            alias_hit_v[a] = (cmt_map[a] == cmt_rel_tag_q[k]);
          end
          still_aliased_v = cmt_rel_valid_q[k] && !cmt_rel_is_fp_q[k] &&
                            (cmt_rel_tag_q[k] != '0) && (|alias_hit_v);
          rel_fire_v      = cmt_rel_valid_q[k] && !still_aliased_v;
          rel_fire_vec[k] = rel_fire_v;
          dup_prev_vec    = '0;
          for (int unsigned j = 0; j < k; j++) begin
            dup_prev_vec[j] = rel_fire_vec[j] && (cmt_rel_tag_q[j] == cmt_rel_tag_q[k]);
          end
          dup_prev_v        = |dup_prev_vec;
          c2_rel_nodup_c[k] = rel_fire_v && !dup_prev_v;
          add_mask_v[k] = rel_fire_v && !dup_prev_v &&
                          (int'(cmt_rel_tag_q[k]) < REN_ENTRIES) && !free_bits[cmt_rel_tag_q[k]];
          rtree[k]   = rel_fire_v ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << cmt_rel_tag_q[k]) : '0;
          ctree[k]   = commit_accepted[k] ? cmt_tag_oh_c[k] : '0;
          ext_dup_vec[k] = rel_fire_v && (cmt_rel_tag_q[k] == free_tag);
        end
        ext_dup_v      = |ext_dup_vec;
        c2_ext_nodup_c = free_accepted && !ext_dup_v;
        add_mask_v[COMMIT_LANES] = c2_ext_nodup_c &&
                                   (int'(free_tag) < REN_ENTRIES) && !free_bits[free_tag];
        c2_add_cnt_c = popcnt16_sat(add_mask_v);
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          logic [15:0] b_add_m;
          logic [REN_BANK_W-1:0] fbank_v;
          b_add_m = 16'd0;
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            logic [REN_BANK_W-1:0] rbank_k;
            rbank_k = cmt_rel_tag_q[k][REN_BANK_W-1:0];
            b_add_m[k] = add_mask_v[k] && (rbank_k == REN_BANK_W'(b));
          end
          fbank_v = free_tag[REN_BANK_W-1:0];
          b_add_m[COMMIT_LANES] = add_mask_v[COMMIT_LANES] && (fbank_v == REN_BANK_W'(b));
          c2_bank_add_c[b] = popcnt16_sat(b_add_m);
        end
      end
      for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
        for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
          rtree[i] = rtree[2*i] | rtree[2*i + 1];
          ctree[i] = ctree[2*i] | ctree[2*i + 1];
        end
      end
      c2_rel_mask_c     = rtree[0];
      c1_cmt_mask_c     = ctree[0];
      same_cycle_free_c = c2_rel_mask_c | (free_accepted ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << free_tag) : '0);
      cmt_owned_q       = (cmt_owned & ~c2_rel_mask_c) | c1_cmt_mask_c;
      cmt_owned_q[0]    = 1'b1;
    end

    always_ff @(posedge clk) begin : cmt_rel_ff
      if (rst) begin
        cmt_rel_valid_q <= '0;
        cmt_rel_is_fp_q <= '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          cmt_rel_tag_q[k] <= '0;
        end
      end else begin
        cmt_rel_valid_q <= cmt_rel_valid_nxt_c;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          cmt_rel_is_fp_q[k] <= (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
          cmt_rel_tag_q[k]   <= cmt_old_tag_c[k];
        end
      end
    end

    // ---- Stage 2B: Speculative RAT Update (O(1) direct mux from Stage-1 winners) ----
    always_comb begin : p1_spec_map_update
      for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
        logic [REN_TAG_W-1:0] base_i;
        logic [EFF_GEN_W-1:0] base_gi;
        base_i  = spec_map[a];    base_gi = spec_gen[a];
        if (br_rec_eff) begin
          base_i  = rec_spec_map_c[a];    base_gi = rec_spec_gen_c[a];
        end
        if (squash_accepted) begin
          base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
        end
        if (flush_restore) begin
          base_i  = cmt_map_q[a];    base_gi = cmt_gen_q[a];
        end
        if (s2_fire_c && ren_s1_rd_hit_i_q[a]) begin
          spec_map_q[a] = s2_eff_tag[ren_s1_rd_lane_i_q[a]];
          spec_gen_q[a] = s2_eff_gen[ren_s1_rd_lane_i_q[a]];
        end else begin
          spec_map_q[a] = base_i;
          spec_gen_q[a] = base_gi;
        end
      end
      if (s2_fire_c && HAS_SWAP_X2_E6 && (|ren_s1_swap_q)) begin
        spec_map_q[SWAP_REG_A] = s2_post_x2_tag_c[LANES-1];
        spec_gen_q[SWAP_REG_A] = s2_post_x2_gen_c[LANES-1];
        spec_map_q[SWAP_REG_B] = s2_post_e6_tag_c[LANES-1];
        spec_gen_q[SWAP_REG_B] = s2_post_e6_gen_c[LANES-1];
      end
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        logic [REN_TAG_W-1:0] base_f;
        logic [EFF_GEN_W-1:0] base_gf;
        base_f  = spec_map_fp[a]; base_gf = spec_gen_fp[a];
        if (br_rec_eff) begin
          base_f  = rec_spec_map_fp_c[a]; base_gf = rec_spec_gen_fp_c[a];
        end
        if (squash_accepted) begin
          base_f  = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
        end
        if (flush_restore) begin
          base_f  = cmt_map_fp_q[a]; base_gf = cmt_gen_fp_q[a];
        end
        if (s2_fire_c && ren_s1_rd_hit_f_q[a]) begin
          spec_map_fp_q[a] = s2_tag_c[ren_s1_rd_lane_f_q[a]];
          spec_gen_fp_q[a] = alloc_new_gen_i[ren_s1_rd_lane_f_q[a]];
        end else begin
          spec_map_fp_q[a] = base_f;
          spec_gen_fp_q[a] = base_gf;
        end
      end
    end

    // ---- Stage 2C: Masks (Stage-1 free_q clear + Stage-2 gen/wb_done update + 0-leak squash) ----
    always_comb begin : p1_masks
      logic [REN_ENTRIES-1:0] s1_clr_c, s2_set_c;
      logic [REN_ENTRIES-1:0] same_cycle_ret_c;
      logic [REN_ENTRIES-1:0] ret_tree [0:CL_P2-1];
      s1_clr_c = s1_fire_c ? s1_alloc_mask_raw_c : '0;
      s2_set_c = s2_fire_c ? ren_s1_alloc_mask_q : '0;

      // Base recovery free mask (ZERO dependency on Stage 1 OR C2 alias checks!).
      free_rec_base_c = free_bits;
      genv_q = gen_valid | s2_set_c;
      wbd_q  = (wb_done & ~s2_set_c) | wb_set_mask_c;
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        gen_q[t] = s2_set_c[t] ? gen_next_c[t] : gen[t];
      end

      // Zero-leak committed-boundary squash using shared cmt_tag_oh_c & cmt_gen_match_c.
      for (int unsigned i = 0; i < CL_P2; i++) ret_tree[i] = '0;
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        ret_tree[k] = (commit_accepted[k] && cmt_gen_match_c[k]) ? cmt_tag_oh_c[k] : '0;
      end
      for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
        for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
          ret_tree[i] = ret_tree[2*i] | ret_tree[2*i + 1];
        end
      end
      same_cycle_ret_c = ret_tree[0];
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        if (squash_accepted && u_live[t] && !same_cycle_ret_c[t]) begin
          free_rec_base_c[t] = 1'b1;
          gen_q[t]           = u_undo_gen_c[t];
          genv_q[t]          = u_prev_valid[t];
          wbd_q[t]           = u_prev_wb[t];
        end
      end

      if (br_rec_eff) begin
`ifdef MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE
        free_rec_base_c = rec_free_no_since_c;
`else
        free_rec_base_c = rec_free_bits_c;
`endif
      end
      if (flush_restore) begin
        free_rec_base_c    = ~cmt_owned & ~c1_cmt_mask_c;
        free_rec_base_c[0] = 1'b0;
        free_rec_q_c       = ~cmt_owned_q;
      end else begin
        free_rec_q_c       = free_rec_base_c | same_cycle_free_c |
                             ((squash_accepted && ren_s1_valid_q) ? ren_s1_alloc_mask_q : '0);
      end
      free_q = alloc_blocked ? free_rec_q_c : ((free_bits & ~s1_clr_c) | (same_cycle_free_c & ~s1_clr_c));
    end

    // ---- Stage 2D: Decoupled 8-Banked Journal (j_tail decoupled from pop_cnt) ----
    localparam int unsigned JBANK_RAW = (LANE_P2 > CL_P2) ? LANE_P2 : CL_P2;
    localparam int unsigned JBANK_N   = (((REN_ROB & (REN_ROB - 1)) == 0) && (REN_ROB >= JBANK_RAW)) ? JBANK_RAW : 1;
    localparam int unsigned JBANK_W   = (JBANK_N <= 1) ? 1 : $clog2(JBANK_N);
    localparam int unsigned JROW_N    = REN_ROB / JBANK_N;
    localparam int unsigned JROW_W    = (JROW_N <= 1) ? 1 : $clog2(JROW_N);

    logic [REN_TAG_W-1:0] j_tag_b [0:JBANK_N-1][0:JROW_N-1];
    logic [JIDX_W-1:0]    j_tail, j_tail_q;
    logic [JBANK_N-1:0]   jbw_en_c;
    logic [JROW_W-1:0]    jbw_row_c [0:JBANK_N-1];
    logic [REN_TAG_W-1:0] jbw_tag_c [0:JBANK_N-1];

    always_comb begin : p1_journal
      logic [REN_TAG_W-1:0]    bank_rd_tag [0:JBANK_N-1];
      logic [REN_TAG_W-1:0]    head_tag_c  [0:COMMIT_LANES-1];
      logic [JPO_W-1:0]        p_map       [0:CL_P2-1][0:COMMIT_LANES];
      logic [JPO_W-1:0]        p_nxt       [0:CL_P2-1][0:COMMIT_LANES];
      logic [JPO_W-1:0]        pop_cnt_v;
      logic [COMMIT_LANES-1:0] pop_valid_c;
      logic [REN_ENTRIES-1:0]  ptree       [0:CL_P2-1];
      logic [REN_JLEN_W-1:0]   rem_cap_c, push_cnt_c, j_len_post_pop_c;
      logic [LANES-1:0]        ovf_bits_c;
      logic [REN_ENTRIES-1:0]  j_push_mask_c;

      // 1. Banked head read: 1 tiny JROW_N:1 mux per bank + rotate by j_head_lo.
      //    Live journal entries are uncommitted (free_bits[t]==0), so their
      //    generation identically equals gen[tag]; reusing cmt_gen_match_c[k]
      //    eliminates j_gen_b entirely (0 FFs, 0 extra muxes/comparators).
      if (JBANK_N > 1) begin : g_jrd_banked
        logic [JBANK_W-1:0] jh_lo;
        logic [JROW_W-1:0]  jh_hi;
        jh_lo = j_head[JBANK_W-1:0];
        jh_hi = (JIDX_W > JBANK_W) ? JROW_W'(j_head >> JBANK_W) : '0;
        for (int unsigned b = 0; b < JBANK_N; b++) begin
          logic [JROW_W-1:0] rr;
          rr = (b < int'(jh_lo)) ? (jh_hi + JROW_W'(1)) : jh_hi;
          bank_rd_tag[b] = j_tag_b[b][rr];
        end
        for (int unsigned d = 0; d < COMMIT_LANES; d++) begin
          logic [JBANK_W-1:0] bs;
          bs = JBANK_W'(int'(jh_lo) + d);
          head_tag_c[d] = bank_rd_tag[bs];
        end
      end else begin : g_jrd_flat
        bank_rd_tag[0] = '0;
        for (int unsigned d = 0; d < COMMIT_LANES; d++) begin
          logic [JROW_W-1:0] ridx;
          ridx = JROW_W'(journal_index(int'(j_head) + d));
          head_tag_c[d] = j_tag_b[0][ridx];
        end
      end

      // 2. Parallel match matrix + pruned 2-half composition for COMMIT_LANES==8.
      if (COMMIT_LANES == 8) begin : g_jpop_pruned8
        logic             jm      [0:7][0:7];
        logic [JPO_W-1:0] s_out   [0:7];
        logic [JPO_W-1:0] s2_tab  [0:3], s3_tab [0:3];
        logic [JPO_W-1:0] s4_tab  [0:7], s5_tab [0:7];
        logic [JPO_W-1:0] s6_tab  [0:7], s7_tab [0:7];
        logic [JPO_W-1:0] s_mid5;
        for (int unsigned k = 0; k < 8; k++) begin
          for (int unsigned s = 0; s < 8; s++) begin
            jm[k][s] = !j_empty_now && commit_accepted[k] && (s < int'(j_len)) &&
                       (head_tag_c[s] == commit_tag[k]) && cmt_gen_match_c[k];
          end
        end
        for (int unsigned k = 0; k < CL_P2; k++) begin
          for (int unsigned s = 0; s <= COMMIT_LANES; s++) begin
            p_map[k][s] = '0;
            p_nxt[k][s] = '0;
          end
        end
        s_out[0] = jm[0][0] ? JPO_W'(1) : JPO_W'(0);
        s_out[1] = jm[0][0] ? (jm[1][1] ? JPO_W'(2) : JPO_W'(1))
                            : (jm[1][0] ? JPO_W'(1) : JPO_W'(0));
        for (int unsigned sb = 0; sb < 4; sb++) begin
          if (sb <= 2) begin
            int unsigned st2;
            st2        = sb + (jm[2][sb] ? 1 : 0);
            s2_tab[sb] = JPO_W'(st2);
            s3_tab[sb] = JPO_W'(st2 + (jm[3][st2] ? 1 : 0));
          end else begin
            s2_tab[sb] = '0;
            s3_tab[sb] = '0;
          end
        end
        s_out[2] = s2_tab[s_out[1][1:0]];
        s_out[3] = s3_tab[s_out[1][1:0]];
        for (int unsigned sb = 0; sb < 8; sb++) begin
          if (sb <= 4) begin
            int unsigned st4;
            st4        = sb + (jm[4][sb] ? 1 : 0);
            s4_tab[sb] = JPO_W'(st4);
            s5_tab[sb] = JPO_W'(st4 + (jm[5][st4] ? 1 : 0));
          end else begin
            s4_tab[sb] = '0;
            s5_tab[sb] = '0;
          end
          if (sb <= 6) begin
            int unsigned st6;
            st6        = sb + (jm[6][sb] ? 1 : 0);
            s6_tab[sb] = JPO_W'(st6);
            s7_tab[sb] = JPO_W'(st6 + (jm[7][st6] ? 1 : 0));
          end else begin
            s6_tab[sb] = '0;
            s7_tab[sb] = '0;
          end
        end
        s_out[4] = s4_tab[s_out[3][2:0]];
        s_mid5   = s5_tab[s_out[3][2:0]];
        s_out[5] = s_mid5;
        s_out[6] = s6_tab[s_mid5[2:0]];
        s_out[7] = s7_tab[s_mid5[2:0]];
        pop_cnt_v = s_out[7];
        for (int unsigned k = 0; k < 8; k++) begin
          logic [JPO_W-1:0] dbef;
          dbef = (k == 0) ? '0 : s_out[k - 1];
          pop_valid_c[k] = (s_out[k] != dbef);
        end
      end else begin : g_jpop_gen
        for (int unsigned k = 0; k < CL_P2; k++) begin
          for (int unsigned s = 0; s <= COMMIT_LANES; s++) begin
            if ((k < COMMIT_LANES) && (s < COMMIT_LANES) && !j_empty_now && commit_accepted[k] &&
                (s < int'(j_len)) && (head_tag_c[s] == commit_tag[k]) && cmt_gen_match_c[k]) begin
              p_map[k][s] = JPO_W'(s + 1);
            end else begin
              p_map[k][s] = JPO_W'(s);
            end
          end
        end
        for (int stg = 0; stg < int'(CL_LOG); stg++) begin
          for (int unsigned k = 0; k < CL_P2; k++) begin
            for (int unsigned s = 0; s <= COMMIT_LANES; s++) begin
              if (k >= (1 << stg)) p_nxt[k][s] = p_map[k][p_map[k - (1 << stg)][s]];
              else                 p_nxt[k][s] = p_map[k][s];
            end
          end
          for (int unsigned k = 0; k < CL_P2; k++) begin
            for (int unsigned s = 0; s <= COMMIT_LANES; s++) p_map[k][s] = p_nxt[k][s];
          end
        end
        pop_cnt_v = p_map[COMMIT_LANES-1][0];
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic [JPO_W-1:0] dbef;
          dbef = (k == 0) ? '0 : p_map[k-1][0];
          pop_valid_c[k] = (p_map[k][0] != dbef);
        end
      end

      // 3. Decoupled Stage-2 push capacity & banked 1W write decode from registered j_tail!
      //    ZERO dependency on pop_cnt_v or j_head (Stage 1 already bounded wants_cnt <= REN_ROB - j_len).
      rem_cap_c = j_empty_now ? REN_JLEN_W'(REN_ROB) : (REN_JLEN_W'(REN_ROB) - j_len);
      ovf_bits_c = '0;
      for (int unsigned k = 0; k < LANES; k++) begin
        ovf_bits_c[k] = s2_fire_c && ren_s1_wants_q[k] && !(REN_JLEN_W'(ren_s1_pfx_wants_q[k]) < rem_cap_c);
      end
      push_cnt_c = s2_fire_c
          ? ((REN_JLEN_W'(ren_s1_wants_cnt_q) <= rem_cap_c) ? REN_JLEN_W'(ren_s1_wants_cnt_q) : rem_cap_c)
          : '0;

      for (int unsigned b = 0; b < JBANK_N; b++) begin
        jbw_en_c[b]  = 1'b0;
        jbw_row_c[b] = '0;
        jbw_tag_c[b] = '0;
      end
      if (JBANK_N > 1) begin : g_jwr_banked
        logic [JBANK_W-1:0] jt_lo;
        logic [JROW_W-1:0]  jt_hi;
        jt_lo = j_empty_now ? '0 : j_tail[JBANK_W-1:0];
        jt_hi = j_empty_now ? '0 : ((JIDX_W > JBANK_W) ? JROW_W'(j_tail >> JBANK_W) : '0);
        for (int unsigned b = 0; b < JBANK_N; b++) begin
          logic [JBANK_W-1:0] off_b;
          off_b        = JBANK_W'(b) - jt_lo;
          jbw_row_c[b] = (b < int'(jt_lo)) ? (jt_hi + JROW_W'(1)) : jt_hi;
          if (s2_fire_c && (REN_JLEN_W'(off_b) < rem_cap_c)) begin
            for (int unsigned k = 0; k < LANES; k++) begin
              if (ren_s1_wants_q[k] && (ren_s1_pfx_wants_q[k] == 4'(off_b))) begin
                jbw_en_c[b]  = 1'b1;
                jbw_tag_c[b] = jbw_tag_c[b] | s2_tag_c[k];
              end
            end
          end
        end
      end

      // 4. Head/Tail/Len/Seq next-state updates (j_tail_pre_alloc_c independent of pop_cnt_v!).
      j_head_q         = j_empty_now ? '0 : ((pop_cnt_v != '0) ? journal_index(int'(j_head) + int'(pop_cnt_v)) : j_head);
      j_head_seq_q     = j_empty_now ? '0 : (j_head_seq + JSEQ_W'(pop_cnt_v));
      j_len_post_pop_c = j_empty_now ? '0 : (j_len - REN_JLEN_W'(pop_cnt_v));
      if (br_rec_eff) begin
        j_len_q  = j_len_post_pop_c - rec_squash_cnt_c;
        j_tail_q = j_empty_now ? '0 : (j_tail - JIDX_W'(rec_squash_cnt_c));
      end else begin
        j_len_q  = j_len_post_pop_c + push_cnt_c;
        j_tail_q = j_empty_now ? JIDX_W'(push_cnt_c) : journal_index(int'(j_tail) + int'(push_cnt_c));
      end
      j_tail_pre_alloc_c = j_empty_now ? '0
          : (br_rec_eff ? (j_head_seq + JSEQ_W'(j_len) - JSEQ_W'(rec_squash_cnt_c))
                        : (j_head_seq + JSEQ_W'(j_len)));
      j_overflow_q = j_overflow;
      if (|ovf_bits_c) j_overflow_q = 1'b1;
      if (j_empty_now || (j_len_q == '0)) j_overflow_q = 1'b0;

      // 5. Fast O(log COMMIT_LANES) u_live_base clear mask reusing shared cmt_tag_oh_c & cmt_gen_match_c.
      for (int unsigned i = 0; i < CL_P2; i++) ptree[i] = '0;
      for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
        ptree[k] = (pop_valid_c[k] && cmt_gen_match_c[k]) ? cmt_tag_oh_c[k] : '0;
      end
      for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
        for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
          ptree[i] = ptree[2*i] | ptree[2*i + 1];
        end
      end
      u_live_base   = j_empty_now ? '0 : (u_live & ~ptree[0]);
      j_push_mask_c = (s2_fire_c && !(|ovf_bits_c)) ? ren_s1_alloc_mask_q : '0;
      u_cap_mask_c  = j_push_mask_c & ~u_live_base;
      u_live_q      = (br_rec_eff ? (u_live_base & ~rec_free_bits_c) : u_live_base) | j_push_mask_c;
    end

    always_ff @(posedge clk) begin : p1_j_tail_ff
      if (rst) j_tail <= '0;
      else     j_tail <= j_tail_q;
    end

    // Intentionally unreset bulk payload banks (1W per bank, gated by j_len/j_head/j_tail).
    if (JBANK_N > 1) begin : g_p1_j_wr_banked
      always_ff @(posedge clk) begin : p1_j_bank_ff
        if (!rst) begin
          for (int unsigned b = 0; b < JBANK_N; b++) begin
            if (jbw_en_c[b]) begin
              j_tag_b[b][jbw_row_c[b]] <= jbw_tag_c[b];
            end
          end
        end
      end
    end else begin : g_p1_j_wr_flat
      always_ff @(posedge clk) begin : p1_j_flat_ff
        if (!rst) begin
          for (int unsigned k = 0; k < LANES; k++) begin
            if (s2_fire_c && ren_s1_wants_q[k]) begin
              logic [JIDX_W-1:0] widx;
              widx = journal_index((j_empty_now ? 0 : int'(j_tail)) + int'(ren_s1_pfx_wants_q[k]));
              j_tag_b[0][widx] <= s2_tag_c[k];
            end
          end
        end
      end
    end

    // ---- Stage 2E: Flipped O(1) Per-Checkpoint Branch Recovery (shared decoders + FP even-lane prune) ----
    if (NUM_BR_CKPT > 0) begin : g_p1_br_ckpt
      logic [REN_TAG_W-1:0]   ckpt_spec_map    [CKPT_N][INT_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   ckpt_spec_gen    [CKPT_N][INT_ARCH_REGS];
      logic [REN_TAG_W-1:0]   ckpt_spec_map_fp [CKPT_N][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   ckpt_spec_gen_fp [CKPT_N][REN_ARCH_REGS];
      logic [JSEQ_W-1:0]      ckpt_j_seq       [CKPT_N];
      logic [REN_ENTRIES-1:0] ckpt_free_bits   [CKPT_N];
      logic [REN_ENTRIES-1:0] ckpt_freed_since [CKPT_N];
      logic [REN_ENTRIES-1:0] s2_lane_tag_oh_c [0:LANES-1];
      logic [LANES-1:0]       s2_rd_wr_i_c     [INT_ARCH_REGS];
      logic [LANES-1:0]       s2_rd_wr_f_c     [REN_ARCH_REGS];
      logic [JSEQ_W-1:0]      rec_diff_c;

      // Shared 1-of-N tag decoders & rd comparators (computed ONCE across all CKPT_N slots!).
      always_comb begin : p1_ckpt_shared_dec
        for (int unsigned k = 0; k < LANES; k++) begin
          s2_lane_tag_oh_c[k] = ren_s1_wants_q[k]
                                ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << s2_tag_c[k]) : '0;
        end
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          s2_rd_wr_i_c[a] = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            logic k_is_fp;
            k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : ren_s1_is_fp_q[k];
            s2_rd_wr_i_c[a][k] = (a != 0) && (ren_s1_wants_q[k] || ren_s1_zero_q[k] || ren_s1_mv_q[k]) &&
                                 !k_is_fp && (ren_s1_rd_q[k] == INT_ARCH_W'(a));
          end
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          s2_rd_wr_f_c[a] = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            logic k_is_fp;
            k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : ren_s1_is_fp_q[k];
            s2_rd_wr_f_c[a][k] = !(DUAL_DST_MODE && ((k & 1) != 0)) &&
                                 ren_s1_wants_q[k] && k_is_fp && (ren_s1_rd_q[k][4:0] == 5'(a));
          end
        end
      end

      for (genvar c = 0; c < CKPT_N; c++) begin : g_ck
        logic                   ck_take_v;
        logic [LANE_IDX_W-1:0]  ck_lane_v;
        logic [LANES-1:0]       le_mask_v;
        logic [REN_TAG_W-1:0]   ck_pmap_v    [INT_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ck_pgen_v    [INT_ARCH_REGS];
        logic [REN_TAG_W-1:0]   ck_pmap_fp_v [REN_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ck_pgen_fp_v [REN_ARCH_REGS];
        logic [REN_ENTRIES-1:0] ck_pfree_v;
        logic [JSEQ_W-1:0]      ck_pjseq_v;

        always_comb begin : ck_ctrl
          logic [REN_ENTRIES-1:0] stree [0:LANE_P2-1];
          ck_take_v = 1'b0;
          ck_lane_v = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            if (s2_fire_c && ren_s1_req_q[k] && br_ckpt_take_i[k] &&
                (br_ckpt_id_i[k*CKPT_ID_W +: CKPT_ID_W] == CKPT_ID_W'(c))) begin
              ck_take_v = 1'b1;
              ck_lane_v = LANE_IDX_W'(k);
            end
          end
          for (int unsigned k = 0; k < LANES; k++) le_mask_v[k] = (k <= int'(ck_lane_v));
          for (int unsigned i = 0; i < LANE_P2; i++) stree[i] = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            stree[k] = !le_mask_v[k] ? s2_lane_tag_oh_c[k] : '0;
          end
          for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
            for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
              stree[i] = stree[2*i] | stree[2*i + 1];
            end
          end
          ck_pfree_v = free_bits | stree[0] | same_cycle_free_c;
          ck_pjseq_v = j_tail_pre_alloc_c +
                       JSEQ_W'(ren_s1_pfx_wants_q[ck_lane_v]) +
                       JSEQ_W'(ren_s1_wants_q[ck_lane_v]);
        end

        for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_ck_reg_i
          always_comb begin : ck_reg_tree_i
            logic [LANE_P2-1:0] hi;
            logic [IMAP_W-1:0]  ti [0:LANE_P2-1];
            hi = '0;
            for (int unsigned i = 0; i < LANE_P2; i++) ti[i] = '0;
            for (int unsigned k = 0; k < LANES; k++) begin
              if (le_mask_v[k] && s2_rd_wr_i_c[a][k]) begin
                hi[k] = 1'b1;
                ti[k] = {s2_eff_gen[k], s2_eff_tag[k]};
              end
            end
            for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
              for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
                ti[i] = hi[2*i + 1] ? ti[2*i + 1] : ti[2*i];
                hi[i] = hi[2*i + 1] | hi[2*i];
              end
            end
            {ck_pgen_v[a], ck_pmap_v[a]} = hi[0] ? ti[0] : {spec_gen[a], spec_map[a]};
            if (HAS_SWAP_X2_E6 && (|ren_s1_swap_q)) begin
              if (a == int'(SWAP_REG_A)) begin
                ck_pmap_v[a] = s2_post_x2_tag_c[ck_lane_v];
                ck_pgen_v[a] = s2_post_x2_gen_c[ck_lane_v];
              end else if (a == int'(SWAP_REG_B)) begin
                ck_pmap_v[a] = s2_post_e6_tag_c[ck_lane_v];
                ck_pgen_v[a] = s2_post_e6_gen_c[ck_lane_v];
              end
            end
          end
        end

        for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_ck_reg_f
          always_comb begin : ck_reg_tree_f
            if (DUAL_DST_MODE && (LANES == 8)) begin : g_ck_fp_even4
              logic [3:0]        hf4;
              logic [IMAP_W-1:0] tf4 [0:3];
              for (int unsigned e = 0; e < 4; e++) begin
                hf4[e] = le_mask_v[2*e] && s2_rd_wr_f_c[a][2*e];
                tf4[e] = hf4[e] ? {alloc_new_gen_i[2*e], s2_tag_c[2*e]} : '0;
              end
              for (int lvl = 0; lvl < 2; lvl++) begin
                for (int unsigned i = 0; i < (4 >> (lvl + 1)); i++) begin
                  tf4[i] = hf4[2*i + 1] ? tf4[2*i + 1] : tf4[2*i];
                  hf4[i] = hf4[2*i + 1] | hf4[2*i];
                end
              end
              {ck_pgen_fp_v[a], ck_pmap_fp_v[a]} = hf4[0] ? tf4[0] : {spec_gen_fp[a], spec_map_fp[a]};
            end else begin : g_ck_fp_gen
              logic [LANE_P2-1:0] hf;
              logic [IMAP_W-1:0]  tf [0:LANE_P2-1];
              hf = '0;
              for (int unsigned i = 0; i < LANE_P2; i++) tf[i] = '0;
              for (int unsigned k = 0; k < LANES; k++) begin
                if (le_mask_v[k] && s2_rd_wr_f_c[a][k]) begin
                  hf[k] = 1'b1;
                  tf[k] = {alloc_new_gen_i[k], s2_tag_c[k]};
                end
              end
              for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
                for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
                  tf[i] = hf[2*i + 1] ? tf[2*i + 1] : tf[2*i];
                  hf[i] = hf[2*i + 1] | hf[2*i];
                end
              end
              {ck_pgen_fp_v[a], ck_pmap_fp_v[a]} = hf[0] ? tf[0] : {spec_gen_fp[a], spec_map_fp[a]};
            end
          end
        end

        // Balanced 2-level kept fanout tree on ck_take_v (<= 64 FFs/leaf vs 1,048 on 1 wire).
        (* keep *) logic [3:0] ck_take_m;
        (* keep *) logic [INT_ARCH_REGS-1:0] ck_take_r;
        (* keep *) logic [3:0] ck_take_f;
        always_comb begin : ck_take_tree
          for (int unsigned m = 0; m < 4; m++) begin
            ck_take_m[m] = ck_take_v;
            ck_take_f[m] = ck_take_m[m];
          end
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            ck_take_r[a] = ck_take_m[2'(a >> 3)];
          end
        end

        always_ff @(posedge clk) begin : ck_slot_ff
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            if (ck_take_r[a]) begin
              ckpt_spec_map[c][a] <= ck_pmap_v[a];
              ckpt_spec_gen[c][a] <= ck_pgen_v[a];
            end
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            if (ck_take_r[a]) begin
              ckpt_spec_map_fp[c][a] <= ck_pmap_fp_v[a];
              ckpt_spec_gen_fp[c][a] <= ck_pgen_fp_v[a];
            end
          end
          if (ck_take_f[0]) ckpt_j_seq[c] <= ck_pjseq_v;
          for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
            if (ck_take_f[2'(t)]) begin
              ckpt_free_bits[c][t]   <= ck_pfree_v[t];
              ckpt_freed_since[c][t] <= 1'b0;
            end else begin
              ckpt_freed_since[c][t] <= ckpt_freed_since[c][t] | same_cycle_free_c[t];
            end
          end
        end
      end

      always_ff @(posedge clk) begin
        if (rst) j_head_seq <= '0;
        else     j_head_seq <= j_head_seq_q;
      end

      // Buffer-friendly one-hot restore decode (prevents raw primary input br_rec_id_i
      // from directly driving 2,900+ unbuffered mux pins during synthesis).
      logic [CKPT_N-1:0] rec_sel_oh_c;
      logic [JSEQ_W-1:0] rec_ckpt_jseq_c;
      always_comb begin : p1_ckpt_rec_mux
        for (int unsigned c = 0; c < CKPT_N; c++) begin
          rec_sel_oh_c[c] = br_rec_eff && (br_rec_id_i == CKPT_ID_W'(c));
        end
        rec_ckpt_jseq_c     = '0;
        rec_free_bits_c     = '0;
        rec_free_no_since_c = '0;
        for (int unsigned c = 0; c < CKPT_N; c++) begin
          if (rec_sel_oh_c[c]) begin
            rec_ckpt_jseq_c     = rec_ckpt_jseq_c     | ckpt_j_seq[c];
            rec_free_bits_c     = rec_free_bits_c     | (ckpt_free_bits[c] | ckpt_freed_since[c]);
            rec_free_no_since_c = rec_free_no_since_c | ckpt_free_bits[c];
          end
        end
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          rec_spec_map_c[a] = '0;
          rec_spec_gen_c[a] = '0;
          for (int unsigned c = 0; c < CKPT_N; c++) begin
            if (rec_sel_oh_c[c]) begin
              rec_spec_map_c[a] = rec_spec_map_c[a] | ckpt_spec_map[c][a];
              rec_spec_gen_c[a] = rec_spec_gen_c[a] | ckpt_spec_gen[c][a];
            end
          end
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          rec_spec_map_fp_c[a] = '0;
          rec_spec_gen_fp_c[a] = '0;
          for (int unsigned c = 0; c < CKPT_N; c++) begin
            if (rec_sel_oh_c[c]) begin
              rec_spec_map_fp_c[a] = rec_spec_map_fp_c[a] | ckpt_spec_map_fp[c][a];
              rec_spec_gen_fp_c[a] = rec_spec_gen_fp_c[a] | ckpt_spec_gen_fp[c][a];
            end
          end
        end
      end

      assign rec_diff_c       = (j_head_seq + JSEQ_W'(j_len)) - rec_ckpt_jseq_c;
      assign rec_squash_cnt_c = (rec_diff_c <= JSEQ_W'(j_len)) ? REN_JLEN_W'(rec_diff_c) : j_len;
    end else begin : g_p1_no_br_ckpt
      assign j_head_seq          = '0;
      assign rec_squash_cnt_c    = '0;
      assign rec_free_bits_c     = '0;
      assign rec_free_no_since_c = '0;
      for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_p1_rec_zero_i
        assign rec_spec_map_c[a] = '0;
        assign rec_spec_gen_c[a] = '0;
      end
      for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_p1_rec_zero_f
        assign rec_spec_map_fp_c[a] = '0;
        assign rec_spec_gen_fp_c[a] = '0;
      end
    end
  end

  // Bulk payload array (gen) is intentionally unreset (SRAM/RF-friendly) and
  // always gated by reset-clean valid vectors. Optional u_prev_gen snapshot
  // array is instantiated only when KEEP_UNDO_GEN=1; otherwise O(1) decrement
  // (gen[t] - 1) recovers the pre-window generation with 0 extra FFs.
  always_ff @(posedge clk) begin
    if (!rst) begin
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        gen[t] <= gen_q[t];
      end
    end
  end

    if (EFF_GEN_W < REN_GEN_W) begin : g_wb_gen_guard
      // Track the last accepted writeback generation per physical tag so
      // compact internal generation counters never wrap back onto the stale
      // generation retained in downstream writeback/PRF tables across repeated
      // speculative mispredictions without writeback.
      logic [REN_ENTRIES-1:0] wb_ever_q;
      logic [EFF_GEN_W-1:0]   wb_gen_q [REN_ENTRIES];
      always_ff @(posedge clk) begin
        if (rst) wb_ever_q <= '0;
        else     wb_ever_q <= wb_ever_q | wb_set_mask_c;
      end
      always_ff @(posedge clk) begin
        if (!rst) begin
          for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
            if (wb_set_mask_c[t]) wb_gen_q[t] <= gen[t];
          end
        end
      end
      assign wb_ever_c = wb_ever_q;
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_wb_gen_rd
        assign wb_gen_c[t] = wb_gen_q[t];
      end
    end else begin : g_no_wb_gen_guard
      assign wb_ever_c = '0;
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_wb_gen_zero
        assign wb_gen_c[t] = '0;
      end
    end

    if (KEEP_UNDO_GEN) begin : g_undo_gen_ff
      logic [EFF_GEN_W-1:0] u_prev_gen [REN_ENTRIES];
      always_ff @(posedge clk) begin
        if (!rst) begin
          for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
            if (u_cap_mask_c[t]) begin
              u_prev_gen[t] <= gen_valid[t] ? gen[t] : '0;
            end
          end
        end
      end
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_undo_gen_rd
        assign u_undo_gen_c[t] = u_prev_valid[t] ? u_prev_gen[t] : '0;
      end
    end else begin : g_undo_gen_dec
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_undo_gen_rd
        logic [EFF_GEN_W-1:0] g_dec1_c;
        logic                 did_skip_c;
        assign g_dec1_c   = gen[t] - EFF_GEN_W'(1);
        assign did_skip_c = (EFF_GEN_W < REN_GEN_W) && !u_prev_wb[t] &&
                            wb_ever_c[t] && (g_dec1_c == wb_gen_c[t]);
        assign u_undo_gen_c[t] = u_prev_valid[t]
                                 ? (did_skip_c ? (gen[t] - EFF_GEN_W'(2)) : g_dec1_c)
                                 : '0;
      end
    end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
        spec_map[a] <= REN_TAG_W'(a); cmt_map[a] <= REN_TAG_W'(a);
        spec_gen[a] <= '0; cmt_gen[a] <= '0;
      end
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
        spec_map_fp[a] <= '0; cmt_map_fp[a] <= '0;
        spec_gen_fp[a] <= '0; cmt_gen_fp[a] <= '0;
      end
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        free_bits[t] <= t >= INT_ARCH_REGS;
        cmt_owned[t] <= t < INT_ARCH_REGS;
      end
      gen_valid <= '0; wb_done <= '0;
      u_live <= '0; u_prev_valid <= '0; u_prev_wb <= '0;
      alloc_ptr <= REN_TAG_W'(INT_ARCH_REGS);
      j_head <= '0; j_len <= '0; j_overflow <= 1'b0;
      ckpt_seen <= 1'b0; ckpt_at_boundary <= 1'b0;
    end else begin
      for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
        spec_map[a] <= spec_map_q[a]; spec_gen[a] <= spec_gen_q[a];
        cmt_map[a] <= cmt_map_q[a]; cmt_gen[a] <= cmt_gen_q[a];
      end
      for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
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
    assign dbg_tag_gen[t*REN_GEN_W +: REN_GEN_W] = zext_gen(gen[t]);
  end
  for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_dbg_map
    assign dbg_spec_map[a*MAP_W +: MAP_W] = {zext_gen(spec_gen[a]), spec_map[a]};
    assign dbg_cmt_map[a*MAP_W +: MAP_W] = {zext_gen(cmt_gen[a]), cmt_map[a]};
    assign dbg_spec_map_fp[a*MAP_W +: MAP_W] = {zext_gen(spec_gen_fp[a]), spec_map_fp[a]};
    assign dbg_cmt_map_fp[a*MAP_W +: MAP_W] = {zext_gen(cmt_gen_fp[a]), cmt_map_fp[a]};
  end
  if (EXT_ARCH_REGS > 0) begin : g_dbg_ext
    for (genvar ea = 0; ea < EXT_ARCH_REGS; ea++) begin : g_dbg_map_ext
      assign dbg_spec_map_ext[ea*MAP_W +: MAP_W] = {zext_gen(spec_gen[REN_ARCH_REGS + ea]), spec_map[REN_ARCH_REGS + ea]};
      assign dbg_cmt_map_ext[ea*MAP_W +: MAP_W]  = {zext_gen(cmt_gen[REN_ARCH_REGS + ea]),  cmt_map[REN_ARCH_REGS + ea]};
    end
  end else begin : g_no_dbg_ext
    assign dbg_spec_map_ext = '0;
    assign dbg_cmt_map_ext  = '0;
  end
  end else begin : g_smt
    // =========================================================================
    // True Shared-Core 2-Way SMT Rename (NUM_THREADS == 2):
    //   * Single shared physical register file free-list (`free_bits`) and
    //     reclaim pool with 1-bit per-tag `tag_tid` ownership tracking.
    //   * Per-thread Speculative RAT (`spec_map_t[0:1]`), Architectural RAT
    //     (`cmt_map_t[0:1]`), partitioned journal (`2 x REN_ROB/2`), and
    //     partitioned branch checkpoints (`CKPT_N` total slots = `2 x CKPT_N/2`,
    //     using single `ckpt_alive_mask` to cut free-mask FFs in half!).
    //   * Single-thread recovery (`flush_restore` / `squash` with `recover_all_i=0`
    //     or `br_rec_valid_i` on `pflush_tid_i`) reclaims ONLY the recovering
    //     thread's speculative tags and leaves sibling thread RAT, checkpoints,
    //     journal, and in-flight physical mappings 100% bit-for-bit untouched!
    // =========================================================================
    localparam int unsigned INIT_OWNED_N = 1 + 2 * (INT_ARCH_REGS - 1); // 63 (EXT=0) or 95 (EXT=16)
    localparam int unsigned J_HALF       = (REN_ROB >= 2) ? (REN_ROB / 2) : 1;
    localparam int unsigned J_HIDX_W     = (J_HALF <= 1) ? 1 : $clog2(J_HALF);
    localparam int unsigned J_HLEN_W     = $clog2(J_HALF + 1);
    localparam int unsigned SMT_CKPT_N   = (NUM_BR_CKPT >= 2) ? NUM_BR_CKPT
                                         : ((NUM_BR_CKPT == 1) ? 2 : 1);
    localparam int unsigned CKPT_PER_T   = (SMT_CKPT_N >= 2) ? (SMT_CKPT_N / 2) : 1;
    localparam int unsigned CKPT_LOC_W   = (CKPT_PER_T <= 1) ? 1 : $clog2(CKPT_PER_T);
    localparam int unsigned SMT_CKID_W   = (SMT_CKPT_N <= 1) ? 1 : $clog2(SMT_CKPT_N);
    localparam logic [REN_ENTRIES-1:0] TAG0_MASK = {{(REN_ENTRIES-1){1'b0}}, 1'b1};

    function automatic logic [J_HIDX_W-1:0] jhalf_index(input int unsigned index);
      if ((J_HALF & (J_HALF - 1)) == 0) begin
        jhalf_index = J_HIDX_W'(index);
      end else begin
        jhalf_index = J_HIDX_W'(index >= J_HALF ? index - J_HALF : index);
      end
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [SMT_CKID_W-1:0] smt_ckpt_slot(
        input logic                 tid,
        input logic [CKPT_ID_W-1:0] cid
    );
      if (CKPT_PER_T <= 1) begin
        smt_ckpt_slot = SMT_CKID_W'(tid);
      end else begin
        smt_ckpt_slot = SMT_CKID_W'({tid, cid[CKPT_LOC_W-1:0]});
      end
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    logic at_c, rt_c, pt_c, rect_c, dbgt_c;
    assign at_c   = alloc_tid_i[0];
    assign rt_c   = ret_tid_i[0];
    assign pt_c   = pflush_tid_i[0];
    assign rect_c = recover_tid_i[0];
    assign dbgt_c = dbg_tid_i[0];

    // Per-thread speculative & architectural RATs (int + FP).
    logic [REN_TAG_W-1:0] spec_map_t    [0:1][INT_ARCH_REGS], spec_map_t_q    [0:1][INT_ARCH_REGS];
    logic [EFF_GEN_W-1:0] spec_gen_t    [0:1][INT_ARCH_REGS], spec_gen_t_q    [0:1][INT_ARCH_REGS];
    logic [REN_TAG_W-1:0] cmt_map_t     [0:1][INT_ARCH_REGS], cmt_map_t_q     [0:1][INT_ARCH_REGS];
    logic [EFF_GEN_W-1:0] cmt_gen_t     [0:1][INT_ARCH_REGS], cmt_gen_t_q     [0:1][INT_ARCH_REGS];
    logic [REN_TAG_W-1:0] spec_map_fp_t [0:1][REN_ARCH_REGS], spec_map_fp_t_q [0:1][REN_ARCH_REGS];
    logic [EFF_GEN_W-1:0] spec_gen_fp_t [0:1][REN_ARCH_REGS], spec_gen_fp_t_q [0:1][REN_ARCH_REGS];
    logic [REN_TAG_W-1:0] cmt_map_fp_t  [0:1][REN_ARCH_REGS], cmt_map_fp_t_q  [0:1][REN_ARCH_REGS];
    logic [EFF_GEN_W-1:0] cmt_gen_fp_t  [0:1][REN_ARCH_REGS], cmt_gen_fp_t_q  [0:1][REN_ARCH_REGS];

    // Single shared PRF free-list, generation table, WB status, & per-tag owner TID.
    logic [REN_ENTRIES-1:0] free_bits, free_q, gen_valid, genv_q, wb_done, wbd_q;
    logic [REN_ENTRIES-1:0] tag_tid, tag_tid_q;
    logic [REN_ENTRIES-1:0] t_tag_mask [0:1];
    logic [REN_ENTRIES-1:0] cmt_owned_t [0:1], cmt_owned_t_q [0:1];
    logic [EFF_GEN_W-1:0]   gen [REN_ENTRIES], gen_q [REN_ENTRIES], gen_next_c [REN_ENTRIES];
    logic [REN_ENTRIES-1:0] wb_ever_c;
    logic [EFF_GEN_W-1:0]   wb_gen_c [REN_ENTRIES];
    logic [REN_TAG_W-1:0]   alloc_ptr, alloc_ptr_q;

    // Shared undo window (filtered per-thread by `tag_tid`) + per-thread journal heads/lens.
    logic [REN_ENTRIES-1:0] u_live, u_live_base, u_live_q;
    logic [REN_ENTRIES-1:0] u_prev_valid, u_prev_wb;
    logic [EFF_GEN_W-1:0]   u_undo_gen_c [REN_ENTRIES];
    logic [REN_ENTRIES-1:0] u_cap_mask_c;

    logic [J_HIDX_W-1:0]    j_head_t [0:1], j_head_t_q [0:1];
    logic [J_HLEN_W-1:0]    j_len_t  [0:1], j_len_t_q  [0:1];
    logic [JSEQ_W-1:0]      j_head_seq_t [0:1], j_head_seq_t_q [0:1];
    logic [1:0]             ckpt_seen_t, ckpt_at_boundary_t;
    logic [1:0]             j_overflow_t, j_overflow_t_q;
    logic [1:0]             j_empty_t_c, spec_eq_cmt_t_c;
    logic [1:0]             flush_t_c, squash_t_c, squash_acc_t_c, br_rec_t_c;
    logic                   alloc_blocked_cur;
    logic [REN_ENTRIES-1:0] same_cycle_free_c;
    logic [REN_ENTRIES-1:0] s1_inflight_mask_c;
    logic [REN_ENTRIES-1:0] wb_not_active_c;
    logic [REN_ENTRIES-1:0] wb_set_mask_c;

    assign t_tag_mask[0] = (~tag_tid) & ~TAG0_MASK;
    assign t_tag_mask[1] = ( tag_tid) & ~TAG0_MASK;

    always_comb begin : smt_gen_next_prep
      for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
        logic [EFF_GEN_W-1:0] g_inc;
        g_inc = gen_valid[t] ? (gen[t] + EFF_GEN_W'(1)) : '0;
        if ((EFF_GEN_W < REN_GEN_W) && wb_ever_c[t] && (g_inc == wb_gen_c[t])) begin
          gen_next_c[t] = g_inc + EFF_GEN_W'(1);
        end else begin
          gen_next_c[t] = g_inc;
        end
      end
    end

    assign wb_not_active_c = free_bits | s1_inflight_mask_c;

    always_comb begin : smt_rec_ctrl
      for (int unsigned th = 0; th < 2; th++) begin
        logic [INT_ARCH_REGS-1:0] neq_i_v;
        logic [REN_ARCH_REGS-1:0] neq_f_v;
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          neq_i_v[a] = (spec_map_t[th][a] != cmt_map_t[th][a]) ||
                       (spec_gen_t[th][a] != cmt_gen_t[th][a]);
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          neq_f_v[a] = (spec_map_fp_t[th][a] != cmt_map_fp_t[th][a]) ||
                       (spec_gen_fp_t[th][a] != cmt_gen_fp_t[th][a]);
        end
        spec_eq_cmt_t_c[th] = !((|neq_i_v) || (|neq_f_v));
        flush_t_c[th]       = flush_restore &&
                              (recover_all_i || !REN_ISOLATE_TID || (rect_c == th[0]));
        squash_t_c[th]      = squash &&
                              (recover_all_i || !REN_ISOLATE_TID || (rect_c == th[0]));
        squash_acc_t_c[th]  = squash_t_c[th] && ckpt_seen_t[th] && ckpt_at_boundary_t[th];
        br_rec_t_c[th]      = (NUM_BR_CKPT > 0) && br_rec_valid_i &&
                              !flush_t_c[th] && !squash_t_c[th] &&
                              (!REN_ISOLATE_TID || (pt_c == th[0]));
        j_empty_t_c[th]     = (ckpt_valid && !squash_t_c[th] && (recover_all_i || (rect_c == th[0]))) ||
                              flush_t_c[th] || squash_acc_t_c[th];
      end
      alloc_blocked_cur = flush_t_c[at_c] || squash_t_c[at_c] || br_rec_t_c[at_c];
    end

    assign ckpt_committed       = recover_all_i ? (&spec_eq_cmt_t_c) : spec_eq_cmt_t_c[rect_c];
    assign squash_underflow     = |(squash_t_c & ~ckpt_seen_t);
    assign squash_not_committed = |(squash_t_c & ckpt_seen_t & ~ckpt_at_boundary_t);
    assign squash_accepted      = |squash_acc_t_c;
    assign journal_overflow     = |j_overflow_t;

    // Shared writeback & explicit free checks (physical tags are globally unique).
    assign wb_stale      = wb_valid && (int'(wb_tag) >= REN_ENTRIES || !gen_valid[wb_tag] ||
                                        wb_not_active_c[wb_tag] || !gen_eq_ext(wb_gen, gen[wb_tag]));
    assign wb1_stale     = wb1_valid && (int'(wb1_tag) >= REN_ENTRIES || !gen_valid[wb1_tag] ||
                                         wb_not_active_c[wb1_tag] || !gen_eq_ext(wb1_gen, gen[wb1_tag]));
    assign free_stale    = free_valid && (int'(free_tag) >= REN_ENTRIES || !gen_valid[free_tag] ||
                                          !gen_eq_ext(free_gen, gen[free_tag]));
    assign wb_duplicate  = wb_valid && !wb_stale && wb_done[wb_tag];
    assign wb_accepted   = wb_valid && !wb_stale && !wb_done[wb_tag];
    assign wb1_duplicate = wb1_valid && !wb1_stale && (wb_done[wb1_tag] || (wb_accepted && (wb1_tag == wb_tag)));
    assign wb1_accepted  = wb1_valid && !wb1_stale && !wb_done[wb1_tag] && !(wb_accepted && (wb1_tag == wb_tag));
    assign free_double   = free_valid && !free_stale && free_bits[free_tag];
    assign free_accepted = free_valid && !free_stale && !free_bits[free_tag];

    if (EXTRA_WB > 0) begin : g_smt_extra_wb
      always_comb begin : p_smt_extra_wb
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
          logic [EWB_N-1:0] dup_q_v;
          t = wbx_tag[p*REN_TAG_W +: REN_TAG_W];
          g = wbx_gen[p*REN_GEN_W +: REN_GEN_W];
          stale_p = wbx_valid[p] && (int'(t) >= REN_ENTRIES || !gen_valid[t] ||
                                     wb_not_active_c[t] || !gen_eq_ext(g, gen[t]));
          wbx_stale[p] = stale_p;
          dup_q_v = '0;
          for (int unsigned q = 0; q < p; q++) begin
            dup_q_v[q] = acc_v[q] && (t == wbx_tag[q*REN_TAG_W +: REN_TAG_W]);
          end
          dup_prior        = (wb_accepted && (t == wb_tag)) || (wb1_accepted && (t == wb1_tag)) || (|dup_q_v);
          wbx_duplicate[p] = wbx_valid[p] && !stale_p && (wb_done[t] || dup_prior);
          acc_v[p]         = wbx_valid[p] && !stale_p && !wb_done[t] && !dup_prior;
          wbx_accepted[p]  = acc_v[p];
        end
      end
    end else begin : g_smt_no_extra_wb
      assign wbx_accepted  = '0;
      assign wbx_stale     = '0;
      assign wbx_duplicate = '0;
    end

    always_comb begin : smt_wb_set_prep
      wb_set_mask_c = '0;
      if (wb_accepted)  wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb_tag);
      if (wb1_accepted) wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wb1_tag);
      if (EXTRA_WB > 0) begin : g_smt_wbd_x
        for (int p = 0; p < int'(EXTRA_WB); p++) begin
          if (wbx_accepted[p]) begin
            wb_set_mask_c = wb_set_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << wbx_tag[p*REN_TAG_W +: REN_TAG_W]);
          end
        end
      end
    end

    if (!PIPE_RENAME) begin : g_smt_pipe0
      // Partitioned journal storage (same total REN_ROB slots: 0..J_HALF-1 = T0, J_HALF..REN_ROB-1 = T1)
      logic [REN_TAG_W-1:0]   j_tag [REN_ROB];
      logic [EFF_GEN_W-1:0]   j_gen [REN_ROB];
      logic                   j_push [0:LANES-1];
      logic [JIDX_W-1:0]      j_idx  [0:LANES-1];
      logic [JSEQ_W-1:0]      j_tail_pre_alloc_c;
      logic [J_HLEN_W-1:0]    rec_squash_cnt_t_c [0:1];
      logic [REN_TAG_W-1:0]   rec_spec_map_t_c    [0:1][INT_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   rec_spec_gen_t_c    [0:1][INT_ARCH_REGS];
      logic [REN_TAG_W-1:0]   rec_spec_map_fp_t_c [0:1][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   rec_spec_gen_fp_t_c [0:1][REN_ARCH_REGS];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [REN_TAG_W-1:0]   post_map_c    [0:LANES-1][INT_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   post_gen_c    [0:LANES-1][INT_ARCH_REGS];
      logic [REN_TAG_W-1:0]   post_map_fp_c [0:LANES-1][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0]   post_gen_fp_c [0:LANES-1][REN_ARCH_REGS];
      logic [JSEQ_W-1:0]      post_j_seq_c  [0:LANES-1];
      logic [REN_ENTRIES-1:0] post_alive_c  [0:LANES-1];
      logic [REN_ENTRIES-1:0] rec_alive_t_c [0:1];
      logic [REN_ENTRIES-1:0] bias_bank_mask [0:LANES-1];
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   wants_tag [0:LANES-1];
      logic [LANES-1:0]       alloc_zero_eff, alloc_mv_eff;
      logic [REN_TAG_W-1:0]   mv_tag_c [0:LANES-1];
      logic [EFF_GEN_W-1:0]   mv_gen_c [0:LANES-1];
      logic [EFF_GEN_W-1:0]   alloc_new_gen_i [0:LANES-1];
      logic                   group_prefix, group_enough;
      int unsigned            group_need;
      logic [REN_TAG_W-1:0]   cmt_old_tag [0:COMMIT_LANES-1];
      logic [EFF_GEN_W-1:0]   cmt_old_gen [0:COMMIT_LANES-1];
      logic                   commit_supersedes [0:COMMIT_LANES-1];

      assign s1_inflight_mask_c = '0;
      assign free_count         = count_free(free_bits);
      assign journal_free_count = j_empty_t_c[at_c]
                                  ? REN_JLEN_W'(J_HALF)
                                  : REN_JLEN_W'(J_HLEN_W'(J_HALF) - j_len_t[at_c]);

      always_comb begin : smt_p0_preflight
        group_need   = 0;
        group_prefix = 1'b1;
        for (int unsigned k = 0; k < LANES; k++) begin
          logic elim_k;
          elim_k = !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) &&
                   (alloc_zero_idiom_i[k] || alloc_mv_en_i[k]);
          wants_tag[k] = alloc_req[k] && (alloc_is_fp[k] || ((alloc_rd_eff[k] != '0) && !elim_k));
          group_need  += int'(wants_tag[k]);
          if (k > 0 && alloc_req[k] && !alloc_req[k-1]) group_prefix = 1'b0;
        end
        group_enough = (group_need <= int'(free_count)) && (group_need <= int'(journal_free_count));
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

      always_comb begin : smt_p0_allocation
        logic [REN_ENTRIES-1:0] available, search;
        logic [REN_TAG_W-1:0]   ptr;
        available = free_bits;
        ptr       = alloc_ptr;
        for (int unsigned k = 0; k < LANES; k++) begin
          alloc_squashed[k]  = alloc_req[k] && alloc_blocked_cur;
          alloc_is_x0[k]     = alloc_req[k] && (alloc_rd_eff[k] == '0) && !alloc_is_fp[k] && !alloc_blocked_cur;
          alloc_accepted[k]  = alloc_req[k] && group_prefix && !alloc_blocked_cur && group_enough;
          alloc_exhausted[k] = alloc_req[k] && group_prefix && !alloc_blocked_cur && (group_need != 0) && !group_enough;
          alloc_new_valid[k] = alloc_accepted[k] && wants_tag[k];
          search             = available;
          if (alloc_bias_en && ((available & bias_bank_mask[k]) != '0)) begin
            search = available & bias_bank_mask[k];
          end
          alloc_new_tag[k]   = scan_free(search, ptr);
          alloc_new_gen_i[k] = gen_next_c[alloc_new_tag[k]];
          alloc_new_gen[k]   = zext_gen(alloc_new_gen_i[k]);
          if (wants_tag[k]) begin
            available[alloc_new_tag[k]] = 1'b0;
            ptr = next_tag(alloc_new_tag[k]);
          end
        end
      end

      always_comb begin : smt_p0_elim_prep
        for (int unsigned k = 0; k < LANES; k++) begin
          alloc_zero_eff[k] = alloc_accepted[k] && !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) && alloc_zero_idiom_i[k];
          alloc_mv_eff[k]   = alloc_accepted[k] && !alloc_is_fp[k] && (alloc_rd_eff[k] != '0) &&
                              !alloc_zero_idiom_i[k] && alloc_mv_en_i[k];
          mv_tag_c[k]       = spec_map_t[at_c][mv_src_eff[k]];
          mv_gen_c[k]       = spec_gen_t[at_c][mv_src_eff[k]];
        end
        for (int unsigned k = 0; k < LANES; k++) begin
          alloc_old_valid[k] = alloc_new_valid[k];
          alloc_old_tag[k]   = alloc_is_fp[k] ? spec_map_fp_t[at_c][alloc_rd[k]] : spec_map_t[at_c][alloc_rd_eff[k]];
          alloc_old_gen[k]   = zext_gen(alloc_is_fp[k] ? spec_gen_fp_t[at_c][alloc_rd[k]] : spec_gen_t[at_c][alloc_rd_eff[k]]);
          for (int unsigned j = 0; j < k; j++) begin
            if ((alloc_new_valid[j] || alloc_zero_eff[j] || alloc_mv_eff[j]) &&
                (alloc_rd_eff[j] == alloc_rd_eff[k]) && (alloc_is_fp[j] == alloc_is_fp[k])) begin
              alloc_old_tag[k] = alloc_zero_eff[j] ? '0 : (alloc_mv_eff[j] ? mv_tag_c[j] : alloc_new_tag[j]);
              alloc_old_gen[k] = alloc_zero_eff[j] ? '0 : (alloc_mv_eff[j] ? zext_gen(mv_gen_c[j]) : alloc_new_gen[j]);
            end
          end
        end
      end

      always_comb begin : smt_p0_rs_read
        for (int unsigned s = 0; s < 3*LANES; s++) begin
          rs_tag[s]    = rs_is_fp[s] ? spec_map_fp_t[at_c][rs_addr[s]] : spec_map_t[at_c][rs_addr_eff[s]];
          rs_gen[s]    = zext_gen(rs_is_fp[s] ? spec_gen_fp_t[at_c][rs_addr[s]] : spec_gen_t[at_c][rs_addr_eff[s]]);
          rs_bypass[s] = 1'b0;
          for (int unsigned j = 0; j < s/3; j++) begin
            if (alloc_new_valid[j] && (alloc_rd_eff[j] == rs_addr_eff[s]) && (alloc_is_fp[j] == rs_is_fp[s])) begin
              rs_tag[s]    = alloc_new_tag[j];
              rs_gen[s]    = alloc_new_gen[j];
              rs_bypass[s] = 1'b1;
            end else if (alloc_zero_eff[j] && (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
              rs_tag[s]    = '0;
              rs_gen[s]    = '0;
              rs_bypass[s] = 1'b0;
            end else if (alloc_mv_eff[j] && (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
              rs_tag[s]    = mv_tag_c[j];
              rs_gen[s]    = zext_gen(mv_gen_c[j]);
              rs_bypass[s] = 1'b0;
            end
          end
          rs_is_x0[s] = !rs_is_fp[s] && ((rs_addr_eff[s] == '0) || (!rs_bypass[s] && (rs_tag[s] == '0)));
          rs_ready[s] = rs_is_x0[s] || (!rs_bypass[s] && wb_done[rs_tag[s]]);
          if (rs_is_x0[s]) begin
            rs_tag[s] = '0;
            rs_gen[s] = '0;
          end
        end
      end

      // Per-thread commit update (targets ONLY `rt_c`; sibling `cmt_map_t[1-rt_c]` untouched!).
      always_comb begin : smt_p0_commit_update
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          commit_x0_dropped[k] = commit_valid[k] && (commit_rd_eff[k] == '0) && !commit_is_fp[k];
          commit_accepted[k]   = commit_valid[k] && ((commit_rd_eff[k] != '0) || commit_is_fp[k]);
          cmt_old_tag[k]       = commit_is_fp[k] ? cmt_map_fp_t[rt_c][commit_rd[k]] : cmt_map_t[rt_c][commit_rd_eff[k]];
          cmt_old_gen[k]       = commit_is_fp[k] ? cmt_gen_fp_t[rt_c][commit_rd[k]] : cmt_gen_t[rt_c][commit_rd_eff[k]];
          for (int unsigned j = 0; j < k; j++) begin
            if (commit_accepted[j] && (commit_rd_eff[j] == commit_rd_eff[k]) && (commit_is_fp[j] == commit_is_fp[k])) begin
              cmt_old_tag[k] = commit_tag[j];
              cmt_old_gen[k] = commit_gen[j][EFF_GEN_W-1:0];
            end
          end
        end
        for (int unsigned th = 0; th < 2; th++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            cmt_map_t_q[th][a] = cmt_map_t[th][a];
            cmt_gen_t_q[th][a] = cmt_gen_t[th][a];
            if (rt_c == th[0]) begin
              for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
                if (commit_accepted[k] && !commit_is_fp[k] && (commit_rd_eff[k] == INT_ARCH_W'(a))) begin
                  cmt_map_t_q[th][a] = commit_tag[k];
                  cmt_gen_t_q[th][a] = commit_gen[k][EFF_GEN_W-1:0];
                end
              end
            end
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            cmt_map_fp_t_q[th][a] = cmt_map_fp_t[th][a];
            cmt_gen_fp_t_q[th][a] = cmt_gen_fp_t[th][a];
            if (rt_c == th[0]) begin
              for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
                if (commit_accepted[k] && commit_is_fp[k] && (commit_rd[k] == 5'(a))) begin
                  cmt_map_fp_t_q[th][a] = commit_tag[k];
                  cmt_gen_fp_t_q[th][a] = commit_gen[k][EFF_GEN_W-1:0];
                end
              end
            end
          end
        end
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic [INT_ARCH_REGS-1:1] alias_hit_v;
          logic still_aliased_v;
          alias_hit_v = '0;
          for (int unsigned a = 1; a < INT_ARCH_REGS; a++) begin
            alias_hit_v[a] = (cmt_map_t_q[rt_c][a] == cmt_old_tag[k]);
          end
          still_aliased_v = commit_accepted[k] && !commit_is_fp[k] &&
                            (cmt_old_tag[k] != '0) && (|alias_hit_v);
          commit_supersedes[k] = commit_accepted[k] && (cmt_old_tag[k] != '0) &&
              ((cmt_old_tag[k] != commit_tag[k]) || !gen_eq_ext(commit_gen[k], cmt_old_gen[k])) &&
              !still_aliased_v;
        end
        for (int unsigned th = 0; th < 2; th++) begin
          cmt_owned_t_q[th] = cmt_owned_t[th];
          if (rt_c == th[0]) begin
            for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
              if (commit_supersedes[k] && (int'(cmt_old_tag[k]) < REN_ENTRIES)) begin
                cmt_owned_t_q[th][cmt_old_tag[k]] = 1'b0;
              end
              if (commit_accepted[k] && (int'(commit_tag[k]) < REN_ENTRIES)) begin
                cmt_owned_t_q[th][commit_tag[k]] = 1'b1;
              end
            end
          end
          cmt_owned_t_q[th][0] = 1'b1;
        end
      end

      always_comb begin : smt_p0_masks
        logic [REN_ENTRIES-1:0] alloc_mask_all, alloc_mask_lane;
        logic [REN_ENTRIES-1:0] same_cycle_ret_c;
        logic [REN_ENTRIES-1:0] pfx_mask;
        logic [REN_ENTRIES-1:0] br_reclaim_all_c, fl_reclaim_all_c;
        logic                   any_av_v;
        logic [REN_TAG_W-1:0]   last_av_tag_v;

        same_cycle_free_c = '0;
        if (free_accepted) same_cycle_free_c = same_cycle_free_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << free_tag);
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          if (commit_supersedes[k]) begin
            same_cycle_free_c = same_cycle_free_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << cmt_old_tag[k]);
          end
        end

        alloc_mask_all = '0;
        pfx_mask       = '0;
        any_av_v       = 1'b0;
        last_av_tag_v  = alloc_ptr;
        for (int unsigned k = 0; k < LANES; k++) begin
          alloc_mask_lane = alloc_new_valid[k]
              ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << alloc_new_tag[k]) : '0;
          alloc_mask_all = alloc_mask_all | alloc_mask_lane;
          if (alloc_new_valid[k]) begin
            any_av_v      = 1'b1;
            last_av_tag_v = alloc_new_tag[k];
          end
          if (NUM_BR_CKPT > 0) begin : g_smt_pf_ck
            pfx_mask        = pfx_mask | alloc_mask_lane;
            post_alive_c[k] = (((~free_bits) & t_tag_mask[at_c]) | pfx_mask) & ~same_cycle_free_c;
          end else begin : g_smt_pf_no
            post_alive_c[k] = '0;
          end
        end
        alloc_ptr_q = any_av_v ? next_tag(last_av_tag_v) : alloc_ptr;

        free_q    = (free_bits & ~alloc_mask_all) | same_cycle_free_c;
        genv_q    = gen_valid | alloc_mask_all;
        wbd_q     = wb_done & ~alloc_mask_all;
        tag_tid_q = at_c ? (tag_tid | alloc_mask_all) : (tag_tid & ~alloc_mask_all);

        for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
          gen_q[t] = alloc_mask_all[t] ? gen_next_c[t] : gen[t];
          same_cycle_ret_c[t] = 1'b0;
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            if (commit_accepted[k] && (commit_tag[k] == REN_TAG_W'(t)) &&
                gen_eq_ext(commit_gen[k], gen[t])) begin
              same_cycle_ret_c[t] = 1'b1;
            end
          end
          // Per-thread O(1) committed-boundary squash: ONLY reclaims recovering thread's tags!
          if (((squash_acc_t_c[0] && t_tag_mask[0][t]) ||
               (squash_acc_t_c[1] && t_tag_mask[1][t])) &&
              u_live[t] && !same_cycle_ret_c[t]) begin
            free_q[t] = 1'b1;
            gen_q[t]  = u_undo_gen_c[t];
            genv_q[t] = u_prev_valid[t];
            wbd_q[t]  = u_prev_wb[t];
          end
        end

        // Per-thread O(1) branch checkpoint reclaim: ONLY reclaims tags owned by recovering thread!
        br_reclaim_all_c = '0;
        if (br_rec_t_c[0]) br_reclaim_all_c = br_reclaim_all_c | ((~free_bits) & t_tag_mask[0] & ~rec_alive_t_c[0]);
        if (br_rec_t_c[1]) br_reclaim_all_c = br_reclaim_all_c | ((~free_bits) & t_tag_mask[1] & ~rec_alive_t_c[1]);
        free_q = free_q | br_reclaim_all_c;

        // Per-thread O(1) full flush reclaim: ONLY reclaims uncommitted tags of flushing thread!
        fl_reclaim_all_c = '0;
        if (flush_t_c[0]) fl_reclaim_all_c = fl_reclaim_all_c | ((~free_bits) & t_tag_mask[0] & ~cmt_owned_t_q[0]);
        if (flush_t_c[1]) fl_reclaim_all_c = fl_reclaim_all_c | ((~free_bits) & t_tag_mask[1] & ~cmt_owned_t_q[1]);
        free_q = free_q | fl_reclaim_all_c;
        free_q[0] = 1'b0;

        wbd_q = wbd_q | wb_set_mask_c;
      end

      always_comb begin : smt_p0_spec_map_update
        for (int unsigned k = 0; k < LANES; k++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            post_map_c[k][a] = '0;
            post_gen_c[k][a] = '0;
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            post_map_fp_c[k][a] = '0;
            post_gen_fp_c[k][a] = '0;
          end
        end
        for (int unsigned th = 0; th < 2; th++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            logic [REN_TAG_W-1:0] base_i, cur_i;
            logic [EFF_GEN_W-1:0] base_gi, cur_gi;
            base_i = spec_map_t[th][a]; base_gi = spec_gen_t[th][a];
            if (br_rec_t_c[th]) begin
              base_i = rec_spec_map_t_c[th][a]; base_gi = rec_spec_gen_t_c[th][a];
            end
            if (squash_acc_t_c[th] || flush_t_c[th]) begin
              base_i = cmt_map_t_q[th][a]; base_gi = cmt_gen_t_q[th][a];
            end
            cur_i = base_i; cur_gi = base_gi;
            if (at_c == th[0]) begin
              for (int unsigned k = 0; k < LANES; k++) begin
                if ((alloc_new_valid[k] || alloc_zero_eff[k] || alloc_mv_eff[k]) &&
                    !alloc_is_fp[k] && (alloc_rd_eff[k] == INT_ARCH_W'(a))) begin
                  cur_i  = alloc_zero_eff[k] ? {REN_TAG_W{1'b0}}
                         : (alloc_mv_eff[k]  ? mv_tag_c[k] : alloc_new_tag[k]);
                  cur_gi = alloc_zero_eff[k] ? {EFF_GEN_W{1'b0}}
                         : (alloc_mv_eff[k]  ? mv_gen_c[k] : alloc_new_gen_i[k]);
                end
                if (NUM_BR_CKPT > 0) begin : g_smt_ps_i
                  post_map_c[k][a] = cur_i; post_gen_c[k][a] = cur_gi;
                end else begin : g_smt_nps_i
                  post_map_c[k][a] = '0; post_gen_c[k][a] = '0;
                end
              end
            end
            spec_map_t_q[th][a] = cur_i; spec_gen_t_q[th][a] = cur_gi;
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            logic [REN_TAG_W-1:0] base_f, cur_f;
            logic [EFF_GEN_W-1:0] base_gf, cur_gf;
            base_f = spec_map_fp_t[th][a]; base_gf = spec_gen_fp_t[th][a];
            if (br_rec_t_c[th]) begin
              base_f = rec_spec_map_fp_t_c[th][a]; base_gf = rec_spec_gen_fp_t_c[th][a];
            end
            if (squash_acc_t_c[th] || flush_t_c[th]) begin
              base_f = cmt_map_fp_t_q[th][a]; base_gf = cmt_gen_fp_t_q[th][a];
            end
            cur_f = base_f; cur_gf = base_gf;
            if (at_c == th[0]) begin
              for (int unsigned k = 0; k < LANES; k++) begin
                if (alloc_new_valid[k] && alloc_is_fp[k] && (alloc_rd[k] == 5'(a))) begin
                  cur_f  = alloc_new_tag[k];
                  cur_gf = alloc_new_gen_i[k];
                end
                if (NUM_BR_CKPT > 0) begin : g_smt_ps_f
                  post_map_fp_c[k][a] = cur_f; post_gen_fp_c[k][a] = cur_gf;
                end else begin : g_smt_nps_f
                  post_map_fp_c[k][a] = '0; post_gen_fp_c[k][a] = '0;
                end
              end
            end
            spec_map_fp_t_q[th][a] = cur_f; spec_gen_fp_t_q[th][a] = cur_gf;
          end
        end
      end

      always_comb begin : smt_p0_journal
        logic [REN_TAG_W-1:0]    head_tag_c [0:COMMIT_LANES-1];
        logic [EFF_GEN_W-1:0]    head_gen_c [0:COMMIT_LANES-1];
        logic [COMMIT_LANES-1:0] pop_valid_c;
        logic [REN_ENTRIES-1:0]  j_push_mask_c;
        logic [REN_ENTRIES-1:0]  br_clr_u_c, fl_clr_u_c;
        int unsigned             pop_cnt;

        for (int unsigned d = 0; d < COMMIT_LANES; d++) begin
          logic [JIDX_W-1:0] ridx;
          ridx = JIDX_W'((rt_c ? J_HALF : 0) + int'(jhalf_index(int'(j_head_t[rt_c]) + d)));
          head_tag_c[d] = j_tag[ridx];
          head_gen_c[d] = j_gen[ridx];
        end

        pop_valid_c = '0;
        pop_cnt     = 0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic [POP_IDX_W-1:0] pidx;
          pidx = POP_IDX_W'(pop_cnt);
          if (!j_empty_t_c[rt_c] && commit_accepted[k] && (int'(j_len_t[rt_c]) > pop_cnt) &&
              (head_tag_c[pidx] == commit_tag[k]) && gen_eq_ext(commit_gen[k], head_gen_c[pidx])) begin
            pop_valid_c[k] = 1'b1;
            pop_cnt        = pop_cnt + 1;
          end
        end

        for (int unsigned th = 0; th < 2; th++) begin
          j_head_t_q[th]     = j_empty_t_c[th] ? '0 : j_head_t[th];
          j_len_t_q[th]      = j_empty_t_c[th] ? '0 : j_len_t[th];
          j_head_seq_t_q[th] = j_empty_t_c[th] ? '0 : j_head_seq_t[th];
          j_overflow_t_q[th] = j_overflow_t[th];
          if ((rt_c == th[0]) && !j_empty_t_c[th] && (pop_cnt != 0)) begin
            j_head_t_q[th]     = jhalf_index(int'(j_head_t[th]) + pop_cnt);
            j_len_t_q[th]      = j_len_t[th] - J_HLEN_W'(pop_cnt);
            j_head_seq_t_q[th] = j_head_seq_t[th] + JSEQ_W'(pop_cnt);
          end
          if (br_rec_t_c[th]) begin
            j_len_t_q[th] = j_len_t_q[th] - rec_squash_cnt_t_c[th];
          end
        end

        j_tail_pre_alloc_c = j_head_seq_t_q[at_c] + JSEQ_W'(j_len_t_q[at_c]);
        j_push_mask_c      = '0;
        begin : b_smt_jpush
          logic [J_HIDX_W-1:0] tail_loc;
          logic [J_HLEN_W-1:0] rem_cap_c, total_push_c;
          logic [15:0]         push_bits_c;
          logic [LANES-1:0]    ovf_bits_c;
          tail_loc    = jhalf_index(int'(j_head_t_q[at_c]) + int'(j_len_t_q[at_c]));
          rem_cap_c   = J_HLEN_W'(J_HALF) - j_len_t_q[at_c];
          push_bits_c = 16'd0;
          ovf_bits_c  = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            logic [15:0] older_av_c;
            logic [3:0]  pfx_k, pfx_incl_k;
            logic        can_push_k;
            older_av_c = 16'd0;
            for (int unsigned j = 0; j < k; j++) older_av_c[j] = alloc_new_valid[j];
            pfx_k       = popcnt16_sat(older_av_c);
            can_push_k  = alloc_new_valid[k] && (J_HLEN_W'(pfx_k) < rem_cap_c);
            j_push[k]   = can_push_k;
            j_idx[k]    = JIDX_W'((at_c ? J_HALF : 0) + int'(jhalf_index(int'(tail_loc) + int'(pfx_k))));
            push_bits_c[k] = can_push_k;
            ovf_bits_c[k]  = alloc_new_valid[k] && !can_push_k;
            if (can_push_k) begin
              j_push_mask_c = j_push_mask_c | ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << alloc_new_tag[k]);
            end
            pfx_incl_k      = popcnt16_sat(push_bits_c);
            post_j_seq_c[k] = j_tail_pre_alloc_c + JSEQ_W'(pfx_incl_k);
          end
          total_push_c = J_HLEN_W'(popcnt16_sat(push_bits_c));
          j_len_t_q[at_c] = j_len_t_q[at_c] + total_push_c;
          if (|ovf_bits_c) j_overflow_t_q[at_c] = 1'b1;
        end
        for (int unsigned th = 0; th < 2; th++) begin
          if (j_empty_t_c[th] || (j_len_t_q[th] == '0)) j_overflow_t_q[th] = 1'b0;
        end

        fl_clr_u_c = (j_empty_t_c[0] ? t_tag_mask[0] : '0) | (j_empty_t_c[1] ? t_tag_mask[1] : '0);
        br_clr_u_c = (br_rec_t_c[0] ? (t_tag_mask[0] & ~rec_alive_t_c[0]) : '0) |
                     (br_rec_t_c[1] ? (t_tag_mask[1] & ~rec_alive_t_c[1]) : '0);
        u_live_base = u_live & ~fl_clr_u_c;
        for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            if (pop_valid_c[k] && (commit_tag[k] == REN_TAG_W'(t)) && gen_eq_ext(commit_gen[k], gen[t])) begin
              u_live_base[t] = 1'b0;
            end
          end
        end
        u_cap_mask_c = j_push_mask_c & ~u_live_base;
        u_live_q     = (u_live_base & ~br_clr_u_c) | j_push_mask_c;
      end

      always_ff @(posedge clk) begin : smt_p0_j_write_ff
        if (!rst) begin
          for (int unsigned k = 0; k < LANES; k++) begin
            if (j_push[k]) begin
              j_tag[j_idx[k]] <= alloc_new_tag[k];
              j_gen[j_idx[k]] <= alloc_new_gen_i[k];
            end
          end
        end
      end

      if (NUM_BR_CKPT > 0) begin : g_smt_p0_br_ckpt
        logic [REN_TAG_W-1:0]   ckpt_spec_map    [SMT_CKPT_N][INT_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ckpt_spec_gen    [SMT_CKPT_N][INT_ARCH_REGS];
        logic [REN_TAG_W-1:0]   ckpt_spec_map_fp [SMT_CKPT_N][REN_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ckpt_spec_gen_fp [SMT_CKPT_N][REN_ARCH_REGS];
        logic [JSEQ_W-1:0]      ckpt_j_seq       [SMT_CKPT_N];
        logic [REN_ENTRIES-1:0] ckpt_alive_mask  [SMT_CKPT_N];

        always_ff @(posedge clk) begin : smt_p0_ck_ff
          for (int unsigned c = 0; c < SMT_CKPT_N; c++) begin
            ckpt_alive_mask[c] <= ckpt_alive_mask[c] & ~same_cycle_free_c;
          end
          for (int unsigned k = 0; k < LANES; k++) begin
            if (br_ckpt_take_i[k] && alloc_accepted[k] && !alloc_blocked_cur) begin
              logic [SMT_CKID_W-1:0] cid_v;
              cid_v = smt_ckpt_slot(at_c, br_ckpt_id_i[k*CKPT_ID_W +: CKPT_ID_W]);
              for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
                ckpt_spec_map[cid_v][a] <= post_map_c[k][a];
                ckpt_spec_gen[cid_v][a] <= post_gen_c[k][a];
              end
              for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
                ckpt_spec_map_fp[cid_v][a] <= post_map_fp_c[k][a];
                ckpt_spec_gen_fp[cid_v][a] <= post_gen_fp_c[k][a];
              end
              ckpt_j_seq[cid_v]      <= post_j_seq_c[k];
              ckpt_alive_mask[cid_v] <= post_alive_c[k];
            end
          end
        end

        always_ff @(posedge clk) begin : smt_p0_jseq_ff
          if (rst) begin
            j_head_seq_t[0] <= '0;
            j_head_seq_t[1] <= '0;
          end else begin
            j_head_seq_t[0] <= j_head_seq_t_q[0];
            j_head_seq_t[1] <= j_head_seq_t_q[1];
          end
        end

        for (genvar th = 0; th < 2; th++) begin : g_smt_p0_rec
          logic [SMT_CKID_W-1:0] rslot_c;
          logic [JSEQ_W-1:0]     rdiff_c;
          assign rslot_c = smt_ckpt_slot(th[0], br_rec_id_i);
          assign rdiff_c = (j_head_seq_t[th] + JSEQ_W'(j_len_t[th])) - ckpt_j_seq[rslot_c];
          assign rec_squash_cnt_t_c[th] = (rdiff_c <= JSEQ_W'(j_len_t[th]))
                                          ? J_HLEN_W'(rdiff_c) : j_len_t[th];
          assign rec_alive_t_c[th] = ckpt_alive_mask[rslot_c];
          for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_rm_i
            assign rec_spec_map_t_c[th][a] = ckpt_spec_map[rslot_c][a];
            assign rec_spec_gen_t_c[th][a] = ckpt_spec_gen[rslot_c][a];
          end
          for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rm_f
            assign rec_spec_map_fp_t_c[th][a] = ckpt_spec_map_fp[rslot_c][a];
            assign rec_spec_gen_fp_t_c[th][a] = ckpt_spec_gen_fp[rslot_c][a];
          end
        end
      end else begin : g_smt_p0_no_br_ckpt
        assign j_head_seq_t[0]       = '0;
        assign j_head_seq_t[1]       = '0;
        assign rec_squash_cnt_t_c[0] = '0;
        assign rec_squash_cnt_t_c[1] = '0;
        assign rec_alive_t_c[0]      = '0;
        assign rec_alive_t_c[1]      = '0;
        for (genvar th = 0; th < 2; th++) begin : g_zth
          for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_za_i
            assign rec_spec_map_t_c[th][a] = '0;
            assign rec_spec_gen_t_c[th][a] = '0;
          end
          for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_za_f
            assign rec_spec_map_fp_t_c[th][a] = '0;
            assign rec_spec_gen_fp_t_c[th][a] = '0;
          end
        end
      end
    end else begin : g_smt_pipe1
      // =======================================================================
      // 2-Stage Pipelined True Shared-Core 2-Way SMT Rename (`PIPE_RENAME == 1`)
      // =======================================================================
      localparam int unsigned JPO_W     = $clog2(COMMIT_LANES + 1);
      localparam int unsigned BANK_ROWS = REN_ENTRIES / REN_BANKS;
      localparam int unsigned BCNT_W    = $clog2(BANK_ROWS + 1);
      localparam int unsigned N_NIB     = (BANK_ROWS + 3) / 4;
      localparam int unsigned N_NIB_P2  = (N_NIB <= 2) ? 2 :
                                          ((N_NIB <= 4) ? 4 :
                                          ((N_NIB <= 8) ? 8 :
                                          ((N_NIB <= 16) ? 16 : 32)));
      localparam int unsigned N_NIB_LOG = $clog2(N_NIB_P2);

      function automatic logic [LANES-1:0] smt_oh_conv(
          input logic [LANES-1:0] a, input logic [LANES-1:0] b);
        logic [LANES-1:0] res;
        for (int unsigned p = 0; p < LANES; p++) begin
          logic [LANES-1:0] terms;
          terms = '0;
          for (int unsigned i = 0; i <= p; i++) terms[i] = a[i] & b[p - i];
          res[p] = |terms;
        end
        smt_oh_conv = res;
      endfunction

      function automatic logic [BCNT_W-1:0] smt_init_bank_free(input int unsigned b);
        int unsigned cnt;
        cnt = 0;
        for (int unsigned r = 0; r < BANK_ROWS; r++) begin
          if ((r * REN_BANKS + b) >= INIT_OWNED_N) cnt = cnt + 1;
        end
        smt_init_bank_free = BCNT_W'(cnt);
      endfunction

      function automatic logic [BCNT_W-1:0] smt_popcnt_bank(input logic [BANK_ROWS-1:0] v);
        logic [BCNT_W-1:0] s_pair [0:3];
        logic [3:0]        bc     [0:7];
        for (int unsigned c = 0; c < 8; c++) begin
          logic [7:0] bv;
          bv = 8'd0;
          for (int unsigned bi = 0; bi < 8; bi++) begin
            if ((8*c + bi) < BANK_ROWS) bv[bi] = v[8*c + bi];
          end
          bc[c] = popcnt8(bv);
        end
        for (int unsigned p = 0; p < 4; p++) begin
          s_pair[p] = BCNT_W'({1'b0, bc[2*p]} + {1'b0, bc[2*p + 1]});
        end
        smt_popcnt_bank = (s_pair[0] + s_pair[1]) + (s_pair[2] + s_pair[3]);
      endfunction

      // Stage 1 -> Stage 2 pipeline registers (with `ren_s1_tid_q`!)
      logic                     ren_s1_valid_q;
      logic                     ren_s1_tid_q;
      logic [LANES-1:0]         ren_s1_req_q;
      logic [LANES-1:0]         ren_s1_wants_q;
      logic [LANES-1:0]         ren_s1_zero_q;
      logic [LANES-1:0]         ren_s1_mv_q;
      logic [LANES-1:0]         ren_s1_is_x0_q;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [LANES-1:0]         ren_s1_is_fp_q;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [3:0]               ren_s1_wants_cnt_q;
      logic [REN_ENTRIES-1:0]   ren_s1_alloc_mask_q;
      logic [REN_TAG_W-1:0]     ren_s1_new_tag_q   [0:LANES-1];
      logic [INT_ARCH_W-1:0]    ren_s1_rd_q        [0:LANES-1];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [INT_ARCH_W-1:0]    ren_s1_mv_src_q    [0:LANES-1];
      logic [3:0]               ren_s1_pfx_wants_q [0:LANES-1];
      logic [LANES-1:0]         ren_s1_waw_hit_q;
      logic [LANE_IDX_W-1:0]    ren_s1_waw_lane_q  [0:LANES-1];
      logic [INT_ARCH_W-1:0]    ren_s1_rs_addr_q   [0:3*LANES-1];
      logic [3*LANES-1:0]       ren_s1_rs_is_fp_q;
      logic [3*LANES-1:0]       ren_s1_rs_hit_q;
      logic [LANE_IDX_W-1:0]    ren_s1_rs_lane_q   [0:3*LANES-1];
      logic [1:0]               ren_s1_rs_kind_q   [0:3*LANES-1];
      /* verilator lint_on UNUSEDSIGNAL */
      logic [INT_ARCH_REGS-1:0] ren_s1_rd_hit_i_q;
      logic [REN_ARCH_REGS-1:0] ren_s1_rd_hit_f_q;
      logic [LANE_IDX_W-1:0]    ren_s1_rd_lane_i_q [INT_ARCH_REGS];
      logic [LANE_IDX_W-1:0]    ren_s1_rd_lane_f_q [REN_ARCH_REGS];

      logic [REN_TAG_W:0]       free_count_q;
      logic [BCNT_W-1:0]        exact_bank_cnt_q [0:REN_BANKS-1];
      logic [BCNT_W-1:0]        rec_bank_cnt_c   [0:REN_BANKS-1];
      logic [REN_TAG_W:0]       rec_free_cnt_c;
      logic [3:0]               c2_add_cnt_c;
      logic [3:0]               c2_bank_add_c    [0:REN_BANKS-1];

      // Pipelined Commit-Free C1 -> C2 registers (tagged with `cmt_rel_tid_q`!)
      logic [COMMIT_LANES-1:0]  cmt_rel_valid_q;
      logic [COMMIT_LANES-1:0]  cmt_rel_is_fp_q;
      logic [COMMIT_LANES-1:0]  cmt_rel_tid_q;
      logic [REN_TAG_W-1:0]     cmt_rel_tag_q    [0:COMMIT_LANES-1];

      logic [LANES-1:0]         s1_wants_tag_c, s1_zero_c, s1_mv_c, s1_is_x0_c;
      logic [3:0]               s1_wants_cnt_c;
      logic [3:0]               s1_pfx_wants_c   [0:LANES-1];
      logic                     s1_any_req_c, s1_group_prefix_c, s1_group_enough_c;
      logic                     s1_can_adv_c, s1_fire_c, s2_fire_c;
      logic                     any_rec_c, s1_tid_rec_c;
      logic [LANES-1:0]         s1_sel_found_c;
      logic [REN_BANK_W-1:0]    s1_sel_bank_c    [0:LANES-1];
      logic [LANE_IDX_W-1:0]    s1_sel_tr_c      [0:LANES-1];
      logic [ROW_W-1:0]         s1_bank_nth_row_c [0:REN_BANKS-1][0:LANES-1];
      logic [3:0]               s1_bank_take_c   [0:REN_BANKS-1];
      logic [REN_TAG_W-1:0]     s1_new_tag_c     [0:LANES-1];
      logic [REN_ENTRIES-1:0]   s1_alloc_mask_raw_c;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [LANES-1:0]         s1_waw_hit_c;
      logic [LANE_IDX_W-1:0]    s1_waw_lane_c    [0:LANES-1];
      /* verilator lint_on UNUSEDSIGNAL */
      logic [3*LANES-1:0]       s1_rs_hit_c;
      logic [LANE_IDX_W-1:0]    s1_rs_lane_c     [0:3*LANES-1];
      logic [1:0]               s1_rs_kind_c     [0:3*LANES-1];
      logic [INT_ARCH_REGS-1:0] s1_rd_hit_i_c;
      logic [REN_ARCH_REGS-1:0] s1_rd_hit_f_c;
      logic [LANE_IDX_W-1:0]    s1_rd_lane_i_c   [INT_ARCH_REGS];
      logic [LANE_IDX_W-1:0]    s1_rd_lane_f_c   [REN_ARCH_REGS];

      logic [REN_TAG_W-1:0]     s2_tag_c         [0:LANES-1];
      logic [EFF_GEN_W-1:0]     alloc_new_gen_i  [0:LANES-1];
      logic [REN_TAG_W-1:0]     mv_tag_s2        [0:LANES-1];
      logic [EFF_GEN_W-1:0]     mv_gen_s2        [0:LANES-1];
      logic [LANES-1:0]         mv_ready_s2;
      logic [REN_TAG_W-1:0]     s2_eff_tag       [0:LANES-1];
      logic [EFF_GEN_W-1:0]     s2_eff_gen       [0:LANES-1];
      logic [COMMIT_LANES-1:0]  cmt_rel_valid_nxt_c;
      logic [REN_TAG_W-1:0]     cmt_old_tag_c    [0:COMMIT_LANES-1];
      logic [EFF_GEN_W-1:0]     cmt_old_gen_c    [0:COMMIT_LANES-1];
      logic [REN_ENTRIES-1:0]   cmt_tag_oh_c     [0:COMMIT_LANES-1];
      logic [COMMIT_LANES-1:0]  cmt_gen_match_c;
      logic [REN_ENTRIES-1:0]   c2_rel_mask_t_c  [0:1];
      logic [REN_ENTRIES-1:0]   c1_cmt_mask_c;
      logic [JSEQ_W-1:0]        j_tail_pre_alloc_c;
      logic [J_HLEN_W-1:0]      rec_squash_cnt_t_c [0:1];
      logic [REN_TAG_W-1:0]     rec_spec_map_t_c    [0:1][INT_ARCH_REGS];
      logic [EFF_GEN_W-1:0]     rec_spec_gen_t_c    [0:1][INT_ARCH_REGS];
      logic [REN_TAG_W-1:0]     rec_spec_map_fp_t_c [0:1][REN_ARCH_REGS];
      logic [EFF_GEN_W-1:0]     rec_spec_gen_fp_t_c [0:1][REN_ARCH_REGS];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [REN_ENTRIES-1:0]   rec_alive_t_c [0:1];
      /* verilator lint_on UNUSEDSIGNAL */

      assign any_rec_c          = (|flush_t_c) || (|squash_t_c) || (|br_rec_t_c);
      assign s1_tid_rec_c       = flush_t_c[ren_s1_tid_q] || squash_t_c[ren_s1_tid_q] || br_rec_t_c[ren_s1_tid_q];
      assign s1_inflight_mask_c = ren_s1_valid_q ? ren_s1_alloc_mask_q : '0;
      assign s2_fire_c          = ren_s1_valid_q && s2_ready_i && !s1_tid_rec_c;
      assign s1_can_adv_c       = !ren_s1_valid_q || s2_ready_i || s1_tid_rec_c;
      assign free_count         = free_count_q;

      always_comb begin : smt_p1_jfree
        logic [J_HLEN_W-1:0] j_rem_raw, j_infl;
        j_rem_raw = j_empty_t_c[at_c] ? J_HLEN_W'(J_HALF) : (J_HLEN_W'(J_HALF) - j_len_t[at_c]);
        j_infl    = (ren_s1_valid_q && (ren_s1_tid_q == at_c)) ? J_HLEN_W'(ren_s1_wants_cnt_q) : '0;
        journal_free_count = (j_rem_raw > j_infl) ? REN_JLEN_W'(j_rem_raw - j_infl) : '0;
      end

      // Exact recovery-cycle popcount directly from `free_q`.
      always_comb begin : smt_p1_rec_popcnt
        logic [REN_TAG_W:0] sum_tree [0:P1_SLICE_P2-1];
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          logic [BANK_ROWS-1:0] bvec;
          for (int unsigned r = 0; r < BANK_ROWS; r++) bvec[r] = free_q[r * REN_BANKS + b];
          rec_bank_cnt_c[b] = smt_popcnt_bank(bvec);
        end
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
          sum_tree[s] = (s < REN_BANKS) ? (REN_TAG_W+1)'(rec_bank_cnt_c[s]) : '0;
        end
        for (int unsigned lvl = 0; lvl < P1_SLICE_LOG; lvl++) begin
          for (int unsigned i = 0; i < (P1_SLICE_P2 >> (lvl + 1)); i++) begin
            sum_tree[i] = sum_tree[2*i] + sum_tree[2*i + 1];
          end
        end
        rec_free_cnt_c = sum_tree[0];
      end

      always_ff @(posedge clk) begin : smt_p1_free_cnt_ff
        if (rst) begin
          free_count_q <= (REN_TAG_W+1)'(REN_ENTRIES - INIT_OWNED_N);
          for (int unsigned b = 0; b < REN_BANKS; b++) begin
            exact_bank_cnt_q[b] <= smt_init_bank_free(b);
          end
        end else if (any_rec_c) begin
          free_count_q <= rec_free_cnt_c;
          for (int unsigned b = 0; b < REN_BANKS; b++) begin
            exact_bank_cnt_q[b] <= rec_bank_cnt_c[b];
          end
        end else begin
          free_count_q <= free_count_q -
                          (s1_fire_c ? {{(REN_TAG_W+1-4){1'b0}}, s1_wants_cnt_c} : '0) +
                          {{(REN_TAG_W+1-4){1'b0}}, c2_add_cnt_c};
          for (int unsigned b = 0; b < REN_BANKS; b++) begin
            exact_bank_cnt_q[b] <= exact_bank_cnt_q[b] -
                                   (s1_fire_c ? BCNT_W'(s1_bank_take_c[b]) : '0) +
                                   BCNT_W'(c2_bank_add_c[b]);
          end
        end
      end

      // Stage 1A: Shared parallel bank-rank free-list allocator
      always_comb begin : smt_p1_stage1_alloc
        logic [BANK_ROWS-1:0]  bank_vec [0:REN_BANKS-1];
        logic [BANK_ROWS-1:0]  row_oh_b [0:REN_BANKS-1][0:LANES-1];
        logic [3:0]            bank_cnt [0:REN_BANKS-1];
        logic [REN_BANK_W-1:0] ptr_bank, ptr_bank_next;
        logic [REN_BANK_W-1:0] s_bank [0:P1_SLICE_P2-1];
        logic [3:0]            s_cnt [0:P1_SLICE_P2-1], s_off [0:P1_SLICE_P2-1];
        logic [3:0]            s_left [0:P1_SLICE_P2-1], s_ovf [0:P1_SLICE_P2-1];
        logic [3:0]            s_ps [0:P1_SLICE_P2-1], s_ps_nxt [0:P1_SLICE_P2-1];
        logic [3:0]            s_excl [0:P1_SLICE_P2], s_base [0:P1_SLICE_P2-1], s_take_tot [0:P1_SLICE_P2-1];
        logic [LANES-1:0]      bias_hit;
        logic [3:0]            brank [0:LANES-1];
        logic [15:0]           w_bits_all, fb_bits_all, bad_bank_mask;
        logic [3:0]            fb_total, bad_bank_cnt;

        s1_any_req_c      = 1'b0;
        s1_group_prefix_c = 1'b1;
        w_bits_all        = 16'd0;
        bad_bank_mask     = 16'd0;
        for (int unsigned k = 0; k < LANES; k++) begin
          logic is_fp_k, elim_k;
          is_fp_k          = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
          s1_any_req_c     = s1_any_req_c | alloc_req[k];
          if (k > 0 && alloc_req[k] && !alloc_req[k-1]) s1_group_prefix_c = 1'b0;
          s1_is_x0_c[k]    = alloc_req[k] && !is_fp_k && (alloc_rd_eff[k] == '0);
          if (DUAL_DST_MODE && ((k & 1) != 0)) begin
            s1_zero_c[k] = 1'b0;
            s1_mv_c[k]   = 1'b0;
          end else begin
            s1_zero_c[k] = alloc_req[k] && !is_fp_k && (alloc_rd_eff[k] != '0) && alloc_zero_idiom_i[k];
            s1_mv_c[k]   = alloc_req[k] && !is_fp_k && (alloc_rd_eff[k] != '0) && !alloc_zero_idiom_i[k] && alloc_mv_en_i[k];
          end
          elim_k            = s1_zero_c[k] || s1_mv_c[k];
          s1_wants_tag_c[k] = alloc_req[k] && (is_fp_k || ((alloc_rd_eff[k] != '0) && !elim_k));
          s1_pfx_wants_c[k] = popcnt16_sat(w_bits_all);
          w_bits_all[k]     = s1_wants_tag_c[k];
          bad_bank_mask[k]  = alloc_bias_en && s1_wants_tag_c[k] && (int'(alloc_bias_bank[k]) >= REN_BANKS);
        end
        s1_wants_cnt_c = popcnt16_sat(w_bits_all);
        bad_bank_cnt   = popcnt16_sat(bad_bank_mask);

        ptr_bank = REN_BANK_W'(alloc_ptr >> ROW_W);
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          bank_cnt[b] = (BCNT_W > 4 && (|exact_bank_cnt_q[b][BCNT_W-1:4]))
                        ? 4'hF : 4'(exact_bank_cnt_q[b]);
        end
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
          s_bank[s] = '0; s_cnt[s] = 4'd0; s_off[s] = 4'd0; s_left[s] = 4'd0;
          s_ovf[s]  = 4'd0; s_ps[s] = 4'd0; s_base[s] = 4'd0; s_take_tot[s] = 4'd0;
        end
        for (int unsigned s = 0; s < REN_BANKS; s++) begin
          int unsigned b_sum;
          logic [REN_BANK_W-1:0] b_rot;
          logic [15:0] nmask;
          logic [3:0]  need_s;
          logic [4:0]  diff_s;
          b_sum     = int'(ptr_bank) + s;
          b_rot     = REN_BANK_W'((b_sum >= REN_BANKS) ? (b_sum - REN_BANKS) : b_sum);
          s_bank[s] = b_rot;
          s_cnt[s]  = (int'(b_rot) < REN_BANKS) ? bank_cnt[b_rot] : 4'd0;
          nmask     = 16'd0;
          for (int unsigned k = 0; k < LANES; k++) begin
            nmask[k] = alloc_bias_en && s1_wants_tag_c[k] && (alloc_bias_bank[k] == b_rot);
          end
          need_s    = popcnt16_sat(nmask);
          diff_s    = {1'b0, s_cnt[s]} - {1'b0, need_s};
          s_off[s]  = alloc_bias_en ? (diff_s[4] ? s_cnt[s] : need_s) : 4'd0;
          s_left[s] = alloc_bias_en ? (diff_s[4] ? 4'd0     : diff_s[3:0]) : s_cnt[s];
          s_ovf[s]  = alloc_bias_en ? (diff_s[4] ? (need_s - s_cnt[s]) : 4'd0) : 4'd0;
          s_ps[s]   = s_left[s];
        end

        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          logic [LANES-1:0] c_nib  [0:N_NIB-1];
          logic [3:0]       loc_oh [0:N_NIB-1][0:3];
          logic [LANES-1:0] ks_cur [0:N_NIB_P2-1];
          logic [LANES-1:0] ks_nxt [0:N_NIB_P2-1];
          for (int unsigned r = 0; r < BANK_ROWS; r++) bank_vec[b][r] = free_bits[r * REN_BANKS + b];
          for (int unsigned g = 0; g < N_NIB; g++) begin
            logic [3:0] nv;
            logic v0, v1, v2, v3, n0, n1, n2, n3;
            nv = 4'd0;
            for (int unsigned bi = 0; bi < 4; bi++) begin
              if ((4*g + bi) < BANK_ROWS) nv[bi] = bank_vec[b][4*g + bi];
            end
            v0 = nv[0]; v1 = nv[1]; v2 = nv[2]; v3 = nv[3];
            n0 = ~v0;   n1 = ~v1;   n2 = ~v2;   n3 = ~v3;
            c_nib[g] = '0;
            c_nib[g][0] = n0 & n1 & n2 & n3;
            if (1 < LANES) c_nib[g][1] = (v0 & n1 & n2 & n3) | (n0 & v1 & n2 & n3) |
                                         (n0 & n1 & v2 & n3) | (n0 & n1 & n2 & v3);
            if (2 < LANES) c_nib[g][2] = (v0 & v1 & n2 & n3) | (v0 & n1 & v2 & n3) |
                                         (v0 & n1 & n2 & v3) | (n0 & v1 & v2 & n3) |
                                         (n0 & v1 & n2 & v3) | (n0 & n1 & v2 & v3);
            if (3 < LANES) c_nib[g][3] = (v0 & v1 & v2 & n3) | (v0 & v1 & n2 & v3) |
                                         (v0 & n1 & v2 & v3) | (n0 & v1 & v2 & v3);
            if (4 < LANES) c_nib[g][4] = v0 & v1 & v2 & v3;
            loc_oh[g][0] = {n0 & n1 & n2 & v3, n0 & n1 & v2, n0 & v1, v0};
            loc_oh[g][1] = {((v0 & n1 & n2) | (n0 & v1 & n2) | (n0 & n1 & v2)) & v3,
                            ((v0 & n1) | (n0 & v1)) & v2, v0 & v1, 1'b0};
            loc_oh[g][2] = {((v0 & v1 & n2) | (v0 & n1 & v2) | (n0 & v1 & v2)) & v3,
                            v0 & v1 & v2, 1'b0, 1'b0};
            loc_oh[g][3] = {v0 & v1 & v2 & v3, 1'b0, 1'b0, 1'b0};
          end
          ks_cur[0] = {{(LANES-1){1'b0}}, 1'b1};
          for (int unsigned g = 1; g < N_NIB_P2; g++) begin
            ks_cur[g] = (g < N_NIB) ? c_nib[g - 1] : {{(LANES-1){1'b0}}, 1'b1};
          end
          for (int unsigned stg = 0; stg < N_NIB_LOG; stg++) begin
            for (int unsigned g = 0; g < N_NIB_P2; g++) begin
              if (g >= (1 << stg)) ks_nxt[g] = smt_oh_conv(ks_cur[g - (1 << stg)], ks_cur[g]);
              else                 ks_nxt[g] = ks_cur[g];
            end
            for (int unsigned g = 0; g < N_NIB_P2; g++) ks_cur[g] = ks_nxt[g];
          end
          for (int unsigned rk = 0; rk < LANES; rk++) begin
            logic [BANK_ROWS-1:0] roh;
            logic [ROW_W-1:0]     renc;
            roh = '0;
            for (int unsigned g = 0; g < N_NIB; g++) begin
              for (int unsigned bi = 0; bi < 4; bi++) begin
                if ((4*g + bi) < BANK_ROWS) begin
                  logic [3:0] hterms;
                  hterms = 4'd0;
                  for (int unsigned lr = 0; lr <= bi; lr++) begin
                    if (lr <= rk) hterms[lr] = ks_cur[g][rk - lr] & loc_oh[g][lr][bi];
                  end
                  roh[4*g + bi] = |hterms;
                end
              end
            end
            row_oh_b[b][rk] = roh;
            for (int unsigned bit_i = 0; bit_i < ROW_W; bit_i++) begin
              logic [BANK_ROWS-1:0] bmask_i;
              bmask_i = '0;
              for (int unsigned r = 0; r < BANK_ROWS; r++) begin
                if (((r >> bit_i) & 1) != 0) bmask_i[r] = roh[r];
              end
              renc[bit_i] = |bmask_i;
            end
            s1_bank_nth_row_c[b][rk] = renc;
          end
        end

        s1_group_enough_c = ({{(REN_TAG_W+1-4){1'b0}}, s1_wants_cnt_c} <= free_count_q) &&
                            (REN_JLEN_W'(s1_wants_cnt_c) <= journal_free_count);
        s1_fire_c = s1_fire_i && !any_rec_c && s1_can_adv_c &&
                    s1_any_req_c && s1_group_prefix_c && s1_group_enough_c;

        for (int unsigned stg = 0; stg < P1_SLICE_LOG; stg++) begin
          for (int unsigned s = 0; s < P1_SLICE_P2; s++) begin
            if (s >= (1 << stg)) s_ps_nxt[s] = sat_add4(s_ps[s], s_ps[s - (1 << stg)]);
            else                 s_ps_nxt[s] = s_ps[s];
          end
          for (int unsigned s = 0; s < P1_SLICE_P2; s++) s_ps[s] = s_ps_nxt[s];
        end
        s_excl[0] = 4'd0;
        for (int unsigned s = 0; s < P1_SLICE_P2; s++) s_excl[s+1] = s_ps[s];
        for (int unsigned s = 0; s < REN_BANKS; s++)   s_base[s]   = s_off[s] - s_excl[s];

        begin : b_smt_fb_tot
          logic [3:0] ovf_tree [0:P1_SLICE_P2-1];
          for (int unsigned s = 0; s < P1_SLICE_P2; s++) ovf_tree[s] = s_ovf[s];
          for (int unsigned lvl = 0; lvl < P1_SLICE_LOG; lvl++) begin
            for (int unsigned i = 0; i < (P1_SLICE_P2 >> (lvl + 1)); i++) begin
              ovf_tree[i] = sat_add4(ovf_tree[2*i], ovf_tree[2*i + 1]);
            end
          end
          fb_total = alloc_bias_en ? sat_add4(ovf_tree[0], bad_bank_cnt) : s1_wants_cnt_c;
        end

        fb_bits_all = 16'd0;
        for (int unsigned k = 0; k < LANES; k++) begin
          logic [15:0] bmask;
          logic [REN_BANK_W-1:0] bk;
          bk    = alloc_bias_bank[k];
          bmask = 16'd0;
          for (int unsigned j = 0; j < k; j++) begin
            bmask[j] = s1_wants_tag_c[j] && (alloc_bias_bank[j] == bk);
          end
          brank[k]       = popcnt16_sat(bmask);
          bias_hit[k]    = alloc_bias_en && s1_wants_tag_c[k] && (int'(bk) < REN_BANKS) &&
                           (brank[k] < bank_cnt[bk]);
          fb_bits_all[k] = s1_wants_tag_c[k] && !bias_hit[k];
        end

        for (int unsigned k = 0; k < LANES; k++) begin
          logic [15:0] fmask;
          logic [3:0] fb_rank, fb_tr, sel_tr;
          logic [REN_BANK_W-1:0] fb_bank;
          logic [ROW_W-1:0] sel_row_s1;
          logic fb_found;
          fmask = 16'd0;
          for (int unsigned j = 0; j < k; j++) fmask[j] = fb_bits_all[j];
          fb_rank  = popcnt16_sat(fmask);
          fb_found = 1'b0;
          fb_bank  = '0;
          fb_tr    = 4'd0;
          for (int unsigned s = 0; s < REN_BANKS; s++) begin
            logic shit;
            logic [3:0] sum_s;
            shit  = (s_excl[s] <= fb_rank) && (fb_rank < s_excl[s+1]);
            sum_s = fb_rank + s_base[s];
            if (shit) begin
              fb_found = 1'b1;
              fb_bank  = fb_bank | s_bank[s];
              fb_tr    = fb_tr   | sum_s;
            end
          end
          sel_row_s1        = '0;
          sel_tr            = bias_hit[k] ? brank[k] : fb_tr;
          s1_sel_found_c[k] = bias_hit[k] ? 1'b1 : fb_found;
          s1_sel_bank_c[k]  = bias_hit[k] ? alloc_bias_bank[k] : fb_bank;
          s1_sel_tr_c[k]    = (int'(sel_tr) < LANES) ? sel_tr[LANE_IDX_W-1:0] : '0;
          if (s1_sel_found_c[k] && (int'(s1_sel_bank_c[k]) < REN_BANKS)) begin
            sel_row_s1 = s1_bank_nth_row_c[s1_sel_bank_c[k]][s1_sel_tr_c[k]];
            if ((REN_BANKS & (REN_BANKS - 1)) == 0) begin
              s1_new_tag_c[k] = {sel_row_s1, s1_sel_bank_c[k]};
            end else begin
              s1_new_tag_c[k] = REN_TAG_W'(int'(sel_row_s1) * REN_BANKS + int'(s1_sel_bank_c[k]));
            end
          end else begin
            s1_new_tag_c[k] = '0;
          end
        end

        for (int unsigned s = 0; s < REN_BANKS; s++) begin
          logic [4:0] fb_sub_lo;
          fb_sub_lo = {1'b0, fb_total} - {1'b0, s_excl[s]};
          if (fb_sub_lo[4] || (fb_sub_lo[3:0] == 4'd0)) s_take_tot[s] = s_off[s];
          else if (fb_total >= s_excl[s+1])             s_take_tot[s] = s_cnt[s];
          else                                          s_take_tot[s] = s_off[s] + fb_sub_lo[3:0];
        end
        s1_alloc_mask_raw_c = '0;
        for (int unsigned b = 0; b < REN_BANKS; b++) begin
          logic [P1_SLICE_LOG-1:0] s_idx;
          logic [LANES-1:0]        take_gt;
          s_idx = (int'(b) >= int'(ptr_bank)) ? P1_SLICE_LOG'(int'(b) - int'(ptr_bank))
                                              : P1_SLICE_LOG'(int'(b) + REN_BANKS - int'(ptr_bank));
          s1_bank_take_c[b] = s_take_tot[s_idx];
          for (int unsigned rk = 0; rk < LANES; rk++) take_gt[rk] = (4'(rk) < s1_bank_take_c[b]);
          for (int unsigned r = 0; r < BANK_ROWS; r++) begin
            logic [LANES-1:0] clr_terms;
            for (int unsigned rk = 0; rk < LANES; rk++) clr_terms[rk] = take_gt[rk] & row_oh_b[b][rk][r];
            s1_alloc_mask_raw_c[r * REN_BANKS + b] = |clr_terms;
          end
        end
        ptr_bank_next = (int'(ptr_bank) == REN_BANKS - 1) ? '0 : (ptr_bank + REN_BANK_W'(1));
        alloc_ptr_q   = s1_fire_c ? {ptr_bank_next, {ROW_W{1'b0}}} : alloc_ptr;
      end

      // Stage 1B: Intra-group deps
      always_comb begin : smt_p1_stage1_deps
        for (int unsigned k = 0; k < LANES; k++) begin
          logic k_fp;
          k_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
          s1_waw_hit_c[k]  = 1'b0;
          s1_waw_lane_c[k] = '0;
          if (EMIT_ALLOC_OLD) begin
            for (int unsigned j = 0; j < k; j++) begin
              logic j_fp;
              j_fp = (DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : alloc_is_fp[j];
              if (s1_wants_tag_c[j] && (alloc_rd_eff[j] == alloc_rd_eff[k]) && (j_fp == k_fp)) begin
                s1_waw_hit_c[k]  = 1'b1;
                s1_waw_lane_c[k] = LANE_IDX_W'(j);
              end
            end
          end
        end
        for (int unsigned s = 0; s < 3*LANES; s++) begin
          s1_rs_hit_c[s]  = 1'b0;
          s1_rs_lane_c[s] = '0;
          s1_rs_kind_c[s] = 2'd0;
          if (!(DUAL_DST_MODE && (((s / 3) & 1) != 0)) && (rs_is_fp[s] || (rs_addr_eff[s] != '0))) begin
            for (int unsigned j = 0; j < s/3; j++) begin
              if (s1_wants_tag_c[j] && (alloc_rd_eff[j] == rs_addr_eff[s]) &&
                  (((DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : alloc_is_fp[j]) == rs_is_fp[s])) begin
                s1_rs_hit_c[s] = 1'b1; s1_rs_lane_c[s] = LANE_IDX_W'(j); s1_rs_kind_c[s] = 2'd0;
              end else if (!(DUAL_DST_MODE && ((j & 1) != 0)) && s1_zero_c[j] &&
                           (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
                s1_rs_hit_c[s] = 1'b1; s1_rs_lane_c[s] = LANE_IDX_W'(j); s1_rs_kind_c[s] = 2'd1;
              end else if (!(DUAL_DST_MODE && ((j & 1) != 0)) && s1_mv_c[j] &&
                           (alloc_rd_eff[j] == rs_addr_eff[s]) && !rs_is_fp[s]) begin
                s1_rs_hit_c[s] = 1'b1; s1_rs_lane_c[s] = LANE_IDX_W'(j); s1_rs_kind_c[s] = 2'd2;
              end
            end
          end
        end
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          s1_rd_hit_i_c[a] = 1'b0; s1_rd_lane_i_c[a] = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            if ((a != 0) && (s1_wants_tag_c[k] || s1_zero_c[k] || s1_mv_c[k]) &&
                !((DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k]) &&
                (alloc_rd_eff[k] == INT_ARCH_W'(a))) begin
              s1_rd_hit_i_c[a] = 1'b1; s1_rd_lane_i_c[a] = LANE_IDX_W'(k);
            end
          end
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          s1_rd_hit_f_c[a] = 1'b0; s1_rd_lane_f_c[a] = '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            if (!(DUAL_DST_MODE && ((k & 1) != 0)) &&
                s1_wants_tag_c[k] && alloc_is_fp[k] && (alloc_rd[k] == 5'(a))) begin
              s1_rd_hit_f_c[a] = 1'b1; s1_rd_lane_f_c[a] = LANE_IDX_W'(k);
            end
          end
        end
      end

      // Stage 1 -> Stage 2 FFs (preserves sibling bundle if sibling is NOT recovering!)
      always_ff @(posedge clk) begin : smt_ren_s1_ff
        if (rst) begin
          ren_s1_valid_q      <= 1'b0;
          ren_s1_tid_q        <= 1'b0;
          ren_s1_req_q        <= '0;
          ren_s1_wants_q      <= '0;
          ren_s1_zero_q       <= '0;
          ren_s1_mv_q         <= '0;
          ren_s1_is_x0_q      <= '0;
          ren_s1_is_fp_q      <= '0;
          ren_s1_wants_cnt_q  <= 4'd0;
          ren_s1_alloc_mask_q <= '0;
          ren_s1_waw_hit_q    <= '0;
          ren_s1_rs_is_fp_q   <= '0;
          ren_s1_rs_hit_q     <= '0;
          ren_s1_rd_hit_i_q   <= '0;
          ren_s1_rd_hit_f_q   <= '0;
          for (int unsigned k = 0; k < LANES; k++) begin
            ren_s1_new_tag_q[k]   <= '0;
            ren_s1_rd_q[k]        <= '0;
            ren_s1_mv_src_q[k]    <= '0;
            ren_s1_pfx_wants_q[k] <= 4'd0;
            ren_s1_waw_lane_q[k]  <= '0;
          end
          for (int unsigned s = 0; s < 3*LANES; s++) begin
            ren_s1_rs_addr_q[s] <= '0;
            ren_s1_rs_lane_q[s] <= '0;
            ren_s1_rs_kind_q[s] <= 2'd0;
          end
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            ren_s1_rd_lane_i_q[a] <= '0;
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            ren_s1_rd_lane_f_q[a] <= '0;
          end
        end else if (ren_s1_valid_q && s1_tid_rec_c) begin
          ren_s1_valid_q <= 1'b0;
        end else if (s1_can_adv_c) begin
          ren_s1_valid_q <= s1_fire_c;
          if (s1_fire_c) begin
            ren_s1_tid_q        <= at_c;
            ren_s1_wants_q      <= s1_wants_tag_c;
            ren_s1_zero_q       <= s1_zero_c;
            ren_s1_mv_q         <= s1_mv_c;
            ren_s1_is_x0_q      <= s1_is_x0_c;
            ren_s1_wants_cnt_q  <= s1_wants_cnt_c;
            ren_s1_alloc_mask_q <= s1_alloc_mask_raw_c;
            ren_s1_waw_hit_q    <= EMIT_ALLOC_OLD ? s1_waw_hit_c : '0;
            ren_s1_rs_hit_q     <= s1_rs_hit_c;
            ren_s1_rd_hit_i_q   <= s1_rd_hit_i_c;
            ren_s1_rd_hit_f_q   <= s1_rd_hit_f_c;
            for (int unsigned k = 0; k < LANES; k++) begin
              ren_s1_req_q[k]       <= alloc_req[k];
              ren_s1_is_fp_q[k]     <= (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : alloc_is_fp[k];
              ren_s1_new_tag_q[k]   <= s1_new_tag_c[k];
              ren_s1_rd_q[k]        <= alloc_rd_eff[k];
              ren_s1_mv_src_q[k]    <= (DUAL_DST_MODE && ((k & 1) != 0)) ? '0 : mv_src_eff[k];
              ren_s1_pfx_wants_q[k] <= s1_pfx_wants_c[k];
              ren_s1_waw_lane_q[k]  <= EMIT_ALLOC_OLD ? s1_waw_lane_c[k] : '0;
            end
            for (int unsigned s = 0; s < 3*LANES; s++) begin
              if (DUAL_DST_MODE && (((s / 3) & 1) != 0)) begin
                ren_s1_rs_addr_q[s] <= '0; ren_s1_rs_is_fp_q[s] <= 1'b0;
                ren_s1_rs_lane_q[s] <= '0; ren_s1_rs_kind_q[s]  <= 2'd0;
              end else begin
                ren_s1_rs_addr_q[s] <= rs_addr_eff[s];  ren_s1_rs_is_fp_q[s] <= rs_is_fp[s];
                ren_s1_rs_lane_q[s] <= s1_rs_lane_c[s]; ren_s1_rs_kind_q[s]  <= s1_rs_kind_c[s];
              end
            end
            for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
              ren_s1_rd_lane_i_q[a] <= s1_rd_lane_i_c[a];
            end
            for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
              ren_s1_rd_lane_f_q[a] <= s1_rd_lane_f_c[a];
            end
          end
        end
      end

      // Stage 2A: Outputs & source RAT lookup (strictly from `ren_s1_tid_q`!)
      always_comb begin : smt_p1_stage2_outputs
        for (int unsigned k = 0; k < LANES; k++) begin
          s2_tag_c[k]        = ren_s1_new_tag_q[k];
          alloc_accepted[k]  = ren_s1_valid_q && ren_s1_req_q[k] && !s1_tid_rec_c;
          alloc_new_valid[k] = ren_s1_valid_q && ren_s1_wants_q[k] && !s1_tid_rec_c;
          alloc_is_x0[k]     = ren_s1_valid_q && ren_s1_is_x0_q[k] && !s1_tid_rec_c;
          alloc_squashed[k]  = ren_s1_valid_q && ren_s1_req_q[k] && s1_tid_rec_c;
          alloc_exhausted[k] = alloc_req[k] && s1_group_prefix_c && !alloc_blocked_cur &&
                               (s1_wants_cnt_c != 4'd0) && !s1_group_enough_c;
          alloc_new_tag[k]   = s2_tag_c[k];
          alloc_new_gen_i[k] = gen_next_c[s2_tag_c[k]];
          alloc_new_gen[k]   = zext_gen(alloc_new_gen_i[k]);
          if (DUAL_DST_MODE && ((k & 1) != 0)) begin
            mv_tag_s2[k] = '0; mv_gen_s2[k] = '0; mv_ready_s2[k] = 1'b1;
            s2_eff_tag[k] = s2_tag_c[k]; s2_eff_gen[k] = alloc_new_gen_i[k];
          end else begin
            logic [REN_TAG_W-1:0] mt_v;
            logic [EFF_GEN_W-1:0] mg_v;
            mt_v = spec_map_t[ren_s1_tid_q][ren_s1_mv_src_q[k]];
            mg_v = spec_gen_t[ren_s1_tid_q][ren_s1_mv_src_q[k]];
            if ((mt_v == '0) || !gen_valid[mt_v]) begin
              mv_tag_s2[k] = '0; mv_gen_s2[k] = '0; mv_ready_s2[k] = 1'b1;
            end else begin
              mv_tag_s2[k] = mt_v; mv_gen_s2[k] = mg_v; mv_ready_s2[k] = wb_done[mt_v];
            end
            s2_eff_tag[k] = ren_s1_zero_q[k] ? '0 : (ren_s1_mv_q[k] ? mv_tag_s2[k] : s2_tag_c[k]);
            s2_eff_gen[k] = ren_s1_zero_q[k] ? '0 : (ren_s1_mv_q[k] ? mv_gen_s2[k] : alloc_new_gen_i[k]);
          end
        end
        for (int unsigned k = 0; k < LANES; k++) begin
          if (EMIT_ALLOC_OLD) begin
            alloc_old_valid[k] = alloc_new_valid[k];
            alloc_old_tag[k]   = ren_s1_waw_hit_q[k]
                ? s2_tag_c[ren_s1_waw_lane_q[k]]
                : (ren_s1_is_fp_q[k] ? spec_map_fp_t[ren_s1_tid_q][ren_s1_rd_q[k][4:0]]
                                     : spec_map_t[ren_s1_tid_q][ren_s1_rd_q[k]]);
            alloc_old_gen[k]   = zext_gen(ren_s1_waw_hit_q[k]
                ? alloc_new_gen_i[ren_s1_waw_lane_q[k]]
                : (ren_s1_is_fp_q[k] ? spec_gen_fp_t[ren_s1_tid_q][ren_s1_rd_q[k][4:0]]
                                     : spec_gen_t[ren_s1_tid_q][ren_s1_rd_q[k]]));
          end else begin
            alloc_old_valid[k] = 1'b0; alloc_old_tag[k] = '0; alloc_old_gen[k] = '0;
          end
        end
        for (int unsigned s = 0; s < 3*LANES; s++) begin
          if (DUAL_DST_MODE && (((s / 3) & 1) != 0)) begin
            rs_tag[s] = '0; rs_gen[s] = '0; rs_bypass[s] = 1'b0; rs_is_x0[s] = 1'b1; rs_ready[s] = 1'b1;
          end else begin
            logic [REN_TAG_W-1:0] b_t, e_t;
            logic [EFF_GEN_W-1:0] b_g, e_g;
            logic s_hit, b_wbd, eff_rdy;
            b_t   = ren_s1_rs_is_fp_q[s] ? spec_map_fp_t[ren_s1_tid_q][ren_s1_rs_addr_q[s][4:0]]
                                         : spec_map_t[ren_s1_tid_q][ren_s1_rs_addr_q[s]];
            b_g   = ren_s1_rs_is_fp_q[s] ? spec_gen_fp_t[ren_s1_tid_q][ren_s1_rs_addr_q[s][4:0]]
                                         : spec_gen_t[ren_s1_tid_q][ren_s1_rs_addr_q[s]];
            b_wbd = wb_done[b_t];
            s_hit = ren_s1_valid_q && !s1_tid_rec_c && ren_s1_rs_hit_q[s];
            e_t   = s2_eff_tag[ren_s1_rs_lane_q[s]];
            e_g   = s2_eff_gen[ren_s1_rs_lane_q[s]];
            rs_tag[s]    = s_hit ? e_t : b_t;
            rs_gen[s]    = zext_gen(s_hit ? e_g : b_g);
            rs_bypass[s] = s_hit && (ren_s1_rs_kind_q[s] == 2'd0);
            rs_is_x0[s]  = !ren_s1_rs_is_fp_q[s] && ((ren_s1_rs_addr_q[s] == '0) || (!rs_bypass[s] && (rs_tag[s] == '0)));
            if (s_hit) begin
              case (ren_s1_rs_kind_q[s])
                2'd0:    eff_rdy = 1'b0;
                2'd1:    eff_rdy = 1'b1;
                default: eff_rdy = mv_ready_s2[ren_s1_rs_lane_q[s]];
              endcase
            end else begin
              eff_rdy = b_wbd;
            end
            rs_ready[s] = rs_is_x0[s] || eff_rdy;
            if (rs_is_x0[s]) begin rs_tag[s] = '0; rs_gen[s] = '0; end
          end
        end
      end

      // Stage C1/C2: Per-thread commit-free
      always_comb begin : smt_p1_commit_c1_c2
        logic [REN_ENTRIES-1:0] rtree0 [0:CL_P2-1], rtree1 [0:CL_P2-1], ctree [0:CL_P2-1];
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          logic [CL_P2-1:0]     ohit;
          logic [IMAP_W-1:0]    otree [0:CL_P2-1];
          logic [REN_TAG_W-1:0] bt;
          logic [EFF_GEN_W-1:0] bg;
          logic k_is_fp;
          k_is_fp              = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
          commit_x0_dropped[k] = commit_valid[k] && (commit_rd_eff[k] == '0) && !k_is_fp;
          commit_accepted[k]   = commit_valid[k] && ((commit_rd_eff[k] != '0) || k_is_fp);
          cmt_tag_oh_c[k]      = (int'(commit_tag[k]) < REN_ENTRIES)
                                 ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << commit_tag[k]) : '0;
          cmt_gen_match_c[k]   = (int'(commit_tag[k]) < REN_ENTRIES) &&
                                 gen_eq_ext(commit_gen[k], gen[commit_tag[k]]);
          bt = k_is_fp ? cmt_map_fp_t[rt_c][commit_rd[k]] : cmt_map_t[rt_c][commit_rd_eff[k]];
          bg = k_is_fp ? cmt_gen_fp_t[rt_c][commit_rd[k]] : cmt_gen_t[rt_c][commit_rd_eff[k]];
          ohit = '0;
          for (int unsigned i = 0; i < CL_P2; i++) otree[i] = '0;
          for (int unsigned j = 0; j < k; j++) begin
            logic j_is_fp;
            j_is_fp = (DUAL_DST_MODE && ((j & 1) != 0)) ? 1'b0 : commit_is_fp[j];
            if (commit_accepted[j] && (commit_rd_eff[j] == commit_rd_eff[k]) && (j_is_fp == k_is_fp)) begin
              ohit[j]  = 1'b1;
              otree[j] = {commit_gen[j][EFF_GEN_W-1:0], commit_tag[j]};
            end
          end
          for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
            for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
              otree[i] = ohit[2*i + 1] ? otree[2*i + 1] : otree[2*i];
              ohit[i]  = ohit[2*i + 1] | ohit[2*i];
            end
          end
          {cmt_old_gen_c[k], cmt_old_tag_c[k]} = ohit[0] ? otree[0] : {bg, bt};
          cmt_rel_valid_nxt_c[k] = commit_accepted[k] && (cmt_old_tag_c[k] != '0) &&
                                   ((cmt_old_tag_c[k] != commit_tag[k]) || !gen_eq_ext(commit_gen[k], cmt_old_gen_c[k]));
        end
        for (int unsigned th = 0; th < 2; th++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            logic [CL_P2-1:0]  hi;
            logic [IMAP_W-1:0] ti [0:CL_P2-1];
            hi = '0;
            for (int unsigned i = 0; i < CL_P2; i++) ti[i] = '0;
            for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
              logic k_is_fp;
              k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
              if ((rt_c == th[0]) && commit_accepted[k] && !k_is_fp && (commit_rd_eff[k] == INT_ARCH_W'(a))) begin
                hi[k] = 1'b1; ti[k] = {commit_gen[k][EFF_GEN_W-1:0], commit_tag[k]};
              end
            end
            for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
              for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
                ti[i] = hi[2*i + 1] ? ti[2*i + 1] : ti[2*i]; hi[i] = hi[2*i + 1] | hi[2*i];
              end
            end
            {cmt_gen_t_q[th][a], cmt_map_t_q[th][a]} = hi[0] ? ti[0] : {cmt_gen_t[th][a], cmt_map_t[th][a]};
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            logic [CL_P2-1:0]  hf;
            logic [IMAP_W-1:0] tf [0:CL_P2-1];
            hf = '0;
            for (int unsigned i = 0; i < CL_P2; i++) tf[i] = '0;
            for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
              logic k_is_fp;
              k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
              if ((rt_c == th[0]) && commit_accepted[k] && k_is_fp && (commit_rd[k] == 5'(a))) begin
                hf[k] = 1'b1; tf[k] = {commit_gen[k][EFF_GEN_W-1:0], commit_tag[k]};
              end
            end
            for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
              for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
                tf[i] = hf[2*i + 1] ? tf[2*i + 1] : tf[2*i]; hf[i] = hf[2*i + 1] | hf[2*i];
              end
            end
            {cmt_gen_fp_t_q[th][a], cmt_map_fp_t_q[th][a]} = hf[0] ? tf[0] : {cmt_gen_fp_t[th][a], cmt_map_fp_t[th][a]};
          end
        end

        begin : b_smt_c2
          logic [COMMIT_LANES-1:0] rel_fire_vec, ext_dup_vec;
          logic [15:0] add_mask_v;
          rel_fire_vec = '0;
          ext_dup_vec  = '0;
          add_mask_v   = 16'd0;
          for (int unsigned i = 0; i < CL_P2; i++) begin rtree0[i] = '0; rtree1[i] = '0; ctree[i] = '0; end
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            logic [INT_ARCH_REGS-1:1] alias_hit_v;
            logic [COMMIT_LANES-1:0]  dup_prev_vec;
            logic still_aliased_v, rel_fire_v, dup_prev_v;
            logic [REN_ENTRIES-1:0]   rel_oh_v;
            alias_hit_v = '0;
            for (int unsigned a = 1; a < INT_ARCH_REGS; a++) begin
              alias_hit_v[a] = (cmt_map_t[cmt_rel_tid_q[k]][a] == cmt_rel_tag_q[k]);
            end
            still_aliased_v = cmt_rel_valid_q[k] && !cmt_rel_is_fp_q[k] &&
                              (cmt_rel_tag_q[k] != '0) && (|alias_hit_v);
            rel_fire_v      = cmt_rel_valid_q[k] && !still_aliased_v;
            rel_fire_vec[k] = rel_fire_v;
            dup_prev_vec    = '0;
            for (int unsigned j = 0; j < k; j++) begin
              dup_prev_vec[j] = rel_fire_vec[j] && (cmt_rel_tag_q[j] == cmt_rel_tag_q[k]);
            end
            dup_prev_v    = |dup_prev_vec;
            add_mask_v[k] = rel_fire_v && !dup_prev_v &&
                            (int'(cmt_rel_tag_q[k]) < REN_ENTRIES) && !free_bits[cmt_rel_tag_q[k]];
            rel_oh_v      = rel_fire_v ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << cmt_rel_tag_q[k]) : '0;
            rtree0[k]     = !cmt_rel_tid_q[k] ? rel_oh_v : '0;
            rtree1[k]     =  cmt_rel_tid_q[k] ? rel_oh_v : '0;
            ctree[k]      = commit_accepted[k] ? cmt_tag_oh_c[k] : '0;
            ext_dup_vec[k] = rel_fire_v && (cmt_rel_tag_q[k] == free_tag);
          end
          add_mask_v[COMMIT_LANES] = free_accepted && !(|ext_dup_vec) &&
                                     (int'(free_tag) < REN_ENTRIES) && !free_bits[free_tag];
          c2_add_cnt_c = popcnt16_sat(add_mask_v);
          for (int unsigned b = 0; b < REN_BANKS; b++) begin
            logic [15:0] b_add_m;
            b_add_m = 16'd0;
            for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
              b_add_m[k] = add_mask_v[k] && (cmt_rel_tag_q[k][REN_BANK_W-1:0] == REN_BANK_W'(b));
            end
            b_add_m[COMMIT_LANES] = add_mask_v[COMMIT_LANES] && (free_tag[REN_BANK_W-1:0] == REN_BANK_W'(b));
            c2_bank_add_c[b]      = popcnt16_sat(b_add_m);
          end
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) begin
            rtree0[i] = rtree0[2*i] | rtree0[2*i + 1];
            rtree1[i] = rtree1[2*i] | rtree1[2*i + 1];
            ctree[i]  = ctree[2*i]  | ctree[2*i + 1];
          end
        end
        c2_rel_mask_t_c[0] = rtree0[0];
        c2_rel_mask_t_c[1] = rtree1[0];
        c1_cmt_mask_c      = ctree[0];
        same_cycle_free_c  = c2_rel_mask_t_c[0] | c2_rel_mask_t_c[1] |
                             (free_accepted ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << free_tag) : '0);
        for (int unsigned th = 0; th < 2; th++) begin
          cmt_owned_t_q[th]    = (cmt_owned_t[th] & ~c2_rel_mask_t_c[th]) |
                                 ((rt_c == th[0]) ? c1_cmt_mask_c : '0);
          cmt_owned_t_q[th][0] = 1'b1;
        end
      end

      always_ff @(posedge clk) begin : smt_cmt_rel_ff
        if (rst) begin
          cmt_rel_valid_q <= '0;
          cmt_rel_is_fp_q <= '0;
          cmt_rel_tid_q   <= '0;
          for (int unsigned k = 0; k < COMMIT_LANES; k++) cmt_rel_tag_q[k] <= '0;
        end else begin
          cmt_rel_valid_q <= cmt_rel_valid_nxt_c;
          for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
            cmt_rel_is_fp_q[k] <= (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : commit_is_fp[k];
            cmt_rel_tid_q[k]   <= rt_c;
            cmt_rel_tag_q[k]   <= cmt_old_tag_c[k];
          end
        end
      end

      // Stage 2B: Per-thread Speculative RAT Update
      always_comb begin : smt_p1_spec_map_update
        for (int unsigned th = 0; th < 2; th++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            logic [REN_TAG_W-1:0] base_i;
            logic [EFF_GEN_W-1:0] base_gi;
            base_i = spec_map_t[th][a]; base_gi = spec_gen_t[th][a];
            if (br_rec_t_c[th]) begin
              base_i = rec_spec_map_t_c[th][a]; base_gi = rec_spec_gen_t_c[th][a];
            end
            if (squash_acc_t_c[th] || flush_t_c[th]) begin
              base_i = cmt_map_t_q[th][a]; base_gi = cmt_gen_t_q[th][a];
            end
            if (s2_fire_c && (ren_s1_tid_q == th[0]) && ren_s1_rd_hit_i_q[a]) begin
              spec_map_t_q[th][a] = s2_eff_tag[ren_s1_rd_lane_i_q[a]];
              spec_gen_t_q[th][a] = s2_eff_gen[ren_s1_rd_lane_i_q[a]];
            end else begin
              spec_map_t_q[th][a] = base_i;
              spec_gen_t_q[th][a] = base_gi;
            end
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            logic [REN_TAG_W-1:0] base_f;
            logic [EFF_GEN_W-1:0] base_gf;
            base_f = spec_map_fp_t[th][a]; base_gf = spec_gen_fp_t[th][a];
            if (br_rec_t_c[th]) begin
              base_f = rec_spec_map_fp_t_c[th][a]; base_gf = rec_spec_gen_fp_t_c[th][a];
            end
            if (squash_acc_t_c[th] || flush_t_c[th]) begin
              base_f = cmt_map_fp_t_q[th][a]; base_gf = cmt_gen_fp_t_q[th][a];
            end
            if (s2_fire_c && (ren_s1_tid_q == th[0]) && ren_s1_rd_hit_f_q[a]) begin
              spec_map_fp_t_q[th][a] = s2_tag_c[ren_s1_rd_lane_f_q[a]];
              spec_gen_fp_t_q[th][a] = alloc_new_gen_i[ren_s1_rd_lane_f_q[a]];
            end else begin
              spec_map_fp_t_q[th][a] = base_f;
              spec_gen_fp_t_q[th][a] = base_gf;
            end
          end
        end
      end

      // Stage 2C: Free-list, `tag_tid`, gen, wb_done & zero-leak per-thread recovery
      always_comb begin : smt_p1_masks
        logic [REN_ENTRIES-1:0] s1_clr_c, s2_set_c;
        logic [REN_ENTRIES-1:0] same_cycle_ret_c;
        logic [REN_ENTRIES-1:0] ret_tree [0:CL_P2-1];
        logic [REN_ENTRIES-1:0] rec_add_c;
        s1_clr_c = s1_fire_c ? s1_alloc_mask_raw_c : '0;
        s2_set_c = s2_fire_c ? ren_s1_alloc_mask_q : '0;

        tag_tid_q = s1_fire_c ? (at_c ? (tag_tid | s1_clr_c) : (tag_tid & ~s1_clr_c)) : tag_tid;
        genv_q    = gen_valid | s2_set_c;
        wbd_q     = (wb_done & ~s2_set_c) | wb_set_mask_c;
        for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
          gen_q[t] = s2_set_c[t] ? gen_next_c[t] : gen[t];
        end

        for (int unsigned i = 0; i < CL_P2; i++) ret_tree[i] = '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          ret_tree[k] = (commit_accepted[k] && cmt_gen_match_c[k]) ? cmt_tag_oh_c[k] : '0;
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) ret_tree[i] = ret_tree[2*i] | ret_tree[2*i + 1];
        end
        same_cycle_ret_c = ret_tree[0];

        rec_add_c = '0;
        for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
          if (((squash_acc_t_c[0] && t_tag_mask[0][t]) ||
               (squash_acc_t_c[1] && t_tag_mask[1][t])) &&
              u_live[t] && !same_cycle_ret_c[t]) begin
            rec_add_c[t] = 1'b1;
            gen_q[t]     = u_undo_gen_c[t];
            genv_q[t]    = u_prev_valid[t];
            wbd_q[t]     = u_prev_wb[t];
          end
        end
        if (ren_s1_valid_q && squash_acc_t_c[ren_s1_tid_q]) begin
          rec_add_c = rec_add_c | ren_s1_alloc_mask_q;
        end
        if (br_rec_t_c[0]) rec_add_c = rec_add_c | ((~free_bits) & t_tag_mask[0] & ~rec_alive_t_c[0]);
        if (br_rec_t_c[1]) rec_add_c = rec_add_c | ((~free_bits) & t_tag_mask[1] & ~rec_alive_t_c[1]);
        if (flush_t_c[0])  rec_add_c = rec_add_c | ((~free_bits) & t_tag_mask[0] & ~cmt_owned_t_q[0]);
        if (flush_t_c[1])  rec_add_c = rec_add_c | ((~free_bits) & t_tag_mask[1] & ~cmt_owned_t_q[1]);

        free_q    = any_rec_c ? (free_bits | rec_add_c | same_cycle_free_c)
                              : ((free_bits & ~s1_clr_c) | (same_cycle_free_c & ~s1_clr_c));
        free_q[0] = 1'b0;
      end

      // Stage 2D: Partitioned journal (`2 x J_HALF`, same total `REN_ROB` entries!)
      logic [REN_TAG_W-1:0] j_tag_flat [0:REN_ROB-1];
      logic [J_HIDX_W-1:0]  j_tail_t [0:1], j_tail_t_q [0:1];

      always_comb begin : smt_p1_journal
        logic [REN_TAG_W-1:0]    head_tag_c [0:COMMIT_LANES-1];
        logic [JPO_W-1:0]        pop_cnt_v;
        logic [COMMIT_LANES-1:0] pop_valid_c;
        logic [REN_ENTRIES-1:0]  ptree [0:CL_P2-1];
        logic [J_HLEN_W-1:0]     rem_cap_c, push_cnt_c, j_len_post_pop_c;
        logic [LANES-1:0]        ovf_bits_c;
        logic [REN_ENTRIES-1:0]  j_push_mask_c, fl_clr_u_c, br_clr_u_c;

        for (int unsigned d = 0; d < COMMIT_LANES; d++) begin
          logic [JIDX_W-1:0] ridx;
          ridx = JIDX_W'((rt_c ? J_HALF : 0) + int'(jhalf_index(int'(j_head_t[rt_c]) + d)));
          head_tag_c[d] = j_tag_flat[ridx];
        end
        pop_cnt_v   = '0;
        pop_valid_c = '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          if (!j_empty_t_c[rt_c] && commit_accepted[k] &&
              (int'(pop_cnt_v) < int'(j_len_t[rt_c])) && (int'(pop_cnt_v) < COMMIT_LANES) &&
              (head_tag_c[pop_cnt_v[POP_IDX_W-1:0]] == commit_tag[k]) && cmt_gen_match_c[k]) begin
            pop_valid_c[k] = 1'b1;
            pop_cnt_v      = pop_cnt_v + JPO_W'(1);
          end
        end

        rem_cap_c  = j_empty_t_c[ren_s1_tid_q] ? J_HLEN_W'(J_HALF) : (J_HLEN_W'(J_HALF) - j_len_t[ren_s1_tid_q]);
        ovf_bits_c = '0;
        for (int unsigned k = 0; k < LANES; k++) begin
          ovf_bits_c[k] = s2_fire_c && ren_s1_wants_q[k] && !(J_HLEN_W'(ren_s1_pfx_wants_q[k]) < rem_cap_c);
        end
        push_cnt_c = s2_fire_c
            ? ((J_HLEN_W'(ren_s1_wants_cnt_q) <= rem_cap_c) ? J_HLEN_W'(ren_s1_wants_cnt_q) : rem_cap_c)
            : '0;

        for (int unsigned th = 0; th < 2; th++) begin
          logic [JPO_W-1:0]    th_pop_v;
          logic [J_HLEN_W-1:0] th_push_v;
          th_pop_v         = (rt_c == th[0]) ? pop_cnt_v : '0;
          th_push_v        = (ren_s1_tid_q == th[0]) ? push_cnt_c : '0;
          j_head_t_q[th]     = j_empty_t_c[th] ? '0
                               : ((th_pop_v != '0) ? jhalf_index(int'(j_head_t[th]) + int'(th_pop_v)) : j_head_t[th]);
          j_head_seq_t_q[th] = j_empty_t_c[th] ? '0 : (j_head_seq_t[th] + JSEQ_W'(th_pop_v));
          j_len_post_pop_c   = j_empty_t_c[th] ? '0 : (j_len_t[th] - J_HLEN_W'(th_pop_v));
          if (br_rec_t_c[th]) begin
            j_len_t_q[th]  = j_len_post_pop_c - rec_squash_cnt_t_c[th];
            j_tail_t_q[th] = j_empty_t_c[th] ? '0 : (j_tail_t[th] - J_HIDX_W'(rec_squash_cnt_t_c[th]));
          end else begin
            j_len_t_q[th]  = j_len_post_pop_c + th_push_v;
            j_tail_t_q[th] = j_empty_t_c[th] ? J_HIDX_W'(th_push_v)
                             : jhalf_index(int'(j_tail_t[th]) + int'(th_push_v));
          end
          j_overflow_t_q[th] = j_overflow_t[th];
          if ((ren_s1_tid_q == th[0]) && (|ovf_bits_c)) j_overflow_t_q[th] = 1'b1;
          if (j_empty_t_c[th] || (j_len_t_q[th] == '0)) j_overflow_t_q[th] = 1'b0;
        end
        j_tail_pre_alloc_c = j_empty_t_c[ren_s1_tid_q] ? '0
            : (br_rec_t_c[ren_s1_tid_q]
               ? (j_head_seq_t[ren_s1_tid_q] + JSEQ_W'(j_len_t[ren_s1_tid_q]) - JSEQ_W'(rec_squash_cnt_t_c[ren_s1_tid_q]))
               : (j_head_seq_t[ren_s1_tid_q] + JSEQ_W'(j_len_t[ren_s1_tid_q])));

        for (int unsigned i = 0; i < CL_P2; i++) ptree[i] = '0;
        for (int unsigned k = 0; k < COMMIT_LANES; k++) begin
          ptree[k] = (pop_valid_c[k] && cmt_gen_match_c[k]) ? cmt_tag_oh_c[k] : '0;
        end
        for (int lvl = 0; lvl < int'(CL_LOG); lvl++) begin
          for (int unsigned i = 0; i < (CL_P2 >> (lvl + 1)); i++) ptree[i] = ptree[2*i] | ptree[2*i + 1];
        end
        fl_clr_u_c    = (j_empty_t_c[0] ? t_tag_mask[0] : '0) | (j_empty_t_c[1] ? t_tag_mask[1] : '0);
        br_clr_u_c    = (br_rec_t_c[0] ? (t_tag_mask[0] & ~rec_alive_t_c[0]) : '0) |
                        (br_rec_t_c[1] ? (t_tag_mask[1] & ~rec_alive_t_c[1]) : '0);
        u_live_base   = u_live & ~fl_clr_u_c & ~ptree[0];
        j_push_mask_c = (s2_fire_c && !(|ovf_bits_c)) ? ren_s1_alloc_mask_q : '0;
        u_cap_mask_c  = j_push_mask_c & ~u_live_base;
        u_live_q      = (u_live_base & ~br_clr_u_c) | j_push_mask_c;
      end

      always_ff @(posedge clk) begin : smt_p1_jtail_ff
        if (rst) begin
          j_tail_t[0] <= '0; j_tail_t[1] <= '0;
        end else begin
          j_tail_t[0] <= j_tail_t_q[0]; j_tail_t[1] <= j_tail_t_q[1];
        end
      end

      always_ff @(posedge clk) begin : smt_p1_jwr_ff
        if (!rst) begin
          for (int unsigned k = 0; k < LANES; k++) begin
            if (s2_fire_c && ren_s1_wants_q[k]) begin
              logic [JIDX_W-1:0] widx;
              widx = JIDX_W'((ren_s1_tid_q ? J_HALF : 0) +
                             int'(jhalf_index((j_empty_t_c[ren_s1_tid_q] ? 0 : int'(j_tail_t[ren_s1_tid_q])) +
                                              int'(ren_s1_pfx_wants_q[k]))));
              j_tag_flat[widx] <= s2_tag_c[k];
            end
          end
        end
      end

      // Stage 2E: Partitioned O(1) Branch Checkpoints (`SMT_CKPT_N` total slots)
      if (NUM_BR_CKPT > 0) begin : g_smt_p1_br_ckpt
        logic [REN_TAG_W-1:0]   ckpt_spec_map    [SMT_CKPT_N][INT_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ckpt_spec_gen    [SMT_CKPT_N][INT_ARCH_REGS];
        logic [REN_TAG_W-1:0]   ckpt_spec_map_fp [SMT_CKPT_N][REN_ARCH_REGS];
        logic [EFF_GEN_W-1:0]   ckpt_spec_gen_fp [SMT_CKPT_N][REN_ARCH_REGS];
        logic [JSEQ_W-1:0]      ckpt_j_seq       [SMT_CKPT_N];
        logic [REN_ENTRIES-1:0] ckpt_alive_mask  [SMT_CKPT_N];
        logic [REN_ENTRIES-1:0] s2_lane_tag_oh_c [0:LANES-1];
        logic [LANES-1:0]       s2_rd_wr_i_c     [INT_ARCH_REGS];
        logic [LANES-1:0]       s2_rd_wr_f_c     [REN_ARCH_REGS];

        always_comb begin : smt_p1_ck_dec
          for (int unsigned k = 0; k < LANES; k++) begin
            s2_lane_tag_oh_c[k] = ren_s1_wants_q[k]
                                  ? ({{(REN_ENTRIES-1){1'b0}}, 1'b1} << s2_tag_c[k]) : '0;
          end
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            s2_rd_wr_i_c[a] = '0;
            for (int unsigned k = 0; k < LANES; k++) begin
              logic k_is_fp;
              k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : ren_s1_is_fp_q[k];
              s2_rd_wr_i_c[a][k] = (a != 0) && (ren_s1_wants_q[k] || ren_s1_zero_q[k] || ren_s1_mv_q[k]) &&
                                   !k_is_fp && (ren_s1_rd_q[k] == INT_ARCH_W'(a));
            end
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            s2_rd_wr_f_c[a] = '0;
            for (int unsigned k = 0; k < LANES; k++) begin
              logic k_is_fp;
              k_is_fp = (DUAL_DST_MODE && ((k & 1) != 0)) ? 1'b0 : ren_s1_is_fp_q[k];
              s2_rd_wr_f_c[a][k] = !(DUAL_DST_MODE && ((k & 1) != 0)) &&
                                   ren_s1_wants_q[k] && k_is_fp && (ren_s1_rd_q[k][4:0] == 5'(a));
            end
          end
        end

        for (genvar c = 0; c < SMT_CKPT_N; c++) begin : g_smt_ck
          localparam bit C_TID = (c >= CKPT_PER_T);
          logic                   ck_take_v;
          logic [LANE_IDX_W-1:0]  ck_lane_v;
          logic [LANES-1:0]       le_mask_v;
          logic [REN_TAG_W-1:0]   ck_pmap_v    [INT_ARCH_REGS];
          logic [EFF_GEN_W-1:0]   ck_pgen_v    [INT_ARCH_REGS];
          logic [REN_TAG_W-1:0]   ck_pmap_fp_v [REN_ARCH_REGS];
          logic [EFF_GEN_W-1:0]   ck_pgen_fp_v [REN_ARCH_REGS];
          logic [REN_ENTRIES-1:0] ck_palive_v;
          logic [JSEQ_W-1:0]      ck_pjseq_v;

          always_comb begin : smt_ck_ctrl
            logic [REN_ENTRIES-1:0] stree [0:LANE_P2-1];
            ck_take_v = 1'b0;
            ck_lane_v = '0;
            for (int unsigned k = 0; k < LANES; k++) begin
              if (s2_fire_c && (ren_s1_tid_q == C_TID) && ren_s1_req_q[k] && br_ckpt_take_i[k] &&
                  (smt_ckpt_slot(ren_s1_tid_q, br_ckpt_id_i[k*CKPT_ID_W +: CKPT_ID_W]) == SMT_CKID_W'(c))) begin
                ck_take_v = 1'b1;
                ck_lane_v = LANE_IDX_W'(k);
              end
            end
            for (int unsigned k = 0; k < LANES; k++) le_mask_v[k] = (k <= int'(ck_lane_v));
            for (int unsigned i = 0; i < LANE_P2; i++) stree[i] = '0;
            for (int unsigned k = 0; k < LANES; k++) stree[k] = !le_mask_v[k] ? s2_lane_tag_oh_c[k] : '0;
            for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
              for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) stree[i] = stree[2*i] | stree[2*i + 1];
            end
            ck_palive_v = (((~free_bits) & t_tag_mask[C_TID]) & ~stree[0]) & ~same_cycle_free_c;
            ck_pjseq_v  = j_tail_pre_alloc_c +
                          JSEQ_W'(ren_s1_pfx_wants_q[ck_lane_v]) +
                          JSEQ_W'(ren_s1_wants_q[ck_lane_v]);
          end

          for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_smt_ck_reg_i
            always_comb begin : smt_ck_reg_tree_i
              logic [LANE_P2-1:0] hi;
              logic [IMAP_W-1:0]  ti [0:LANE_P2-1];
              hi = '0;
              for (int unsigned i = 0; i < LANE_P2; i++) ti[i] = '0;
              for (int unsigned k = 0; k < LANES; k++) begin
                if (le_mask_v[k] && s2_rd_wr_i_c[a][k]) begin hi[k] = 1'b1; ti[k] = {s2_eff_gen[k], s2_eff_tag[k]}; end
              end
              for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
                for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
                  ti[i] = hi[2*i + 1] ? ti[2*i + 1] : ti[2*i]; hi[i] = hi[2*i + 1] | hi[2*i];
                end
              end
              {ck_pgen_v[a], ck_pmap_v[a]} = hi[0] ? ti[0] : {spec_gen_t[C_TID][a], spec_map_t[C_TID][a]};
            end
          end

          for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_smt_ck_reg_f
            always_comb begin : smt_ck_reg_tree_f
              logic [LANE_P2-1:0] hf;
              logic [IMAP_W-1:0]  tf [0:LANE_P2-1];
              hf = '0;
              for (int unsigned i = 0; i < LANE_P2; i++) tf[i] = '0;
              for (int unsigned k = 0; k < LANES; k++) begin
                if (le_mask_v[k] && s2_rd_wr_f_c[a][k]) begin hf[k] = 1'b1; tf[k] = {alloc_new_gen_i[k], s2_tag_c[k]}; end
              end
              for (int lvl = 0; lvl < int'(LANE_LOG); lvl++) begin
                for (int unsigned i = 0; i < (LANE_P2 >> (lvl + 1)); i++) begin
                  tf[i] = hf[2*i + 1] ? tf[2*i + 1] : tf[2*i]; hf[i] = hf[2*i + 1] | hf[2*i];
                end
              end
              {ck_pgen_fp_v[a], ck_pmap_fp_v[a]} = hf[0] ? tf[0] : {spec_gen_fp_t[C_TID][a], spec_map_fp_t[C_TID][a]};
            end
          end

          always_ff @(posedge clk) begin : smt_ck_slot_ff
            if (ck_take_v) begin
              for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
                ckpt_spec_map[c][a] <= ck_pmap_v[a];
                ckpt_spec_gen[c][a] <= ck_pgen_v[a];
              end
              for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
                ckpt_spec_map_fp[c][a] <= ck_pmap_fp_v[a];
                ckpt_spec_gen_fp[c][a] <= ck_pgen_fp_v[a];
              end
              ckpt_j_seq[c]      <= ck_pjseq_v;
              ckpt_alive_mask[c] <= ck_palive_v;
            end else begin
              ckpt_alive_mask[c] <= ckpt_alive_mask[c] & ~same_cycle_free_c;
            end
          end
        end

        always_ff @(posedge clk) begin : smt_p1_jseq_ff
          if (rst) begin j_head_seq_t[0] <= '0; j_head_seq_t[1] <= '0; end
          else     begin j_head_seq_t[0] <= j_head_seq_t_q[0]; j_head_seq_t[1] <= j_head_seq_t_q[1]; end
        end

        for (genvar th = 0; th < 2; th++) begin : g_smt_p1_rec
          logic [SMT_CKID_W-1:0] rslot_c;
          logic [JSEQ_W-1:0]     rdiff_c;
          assign rslot_c = smt_ckpt_slot(th[0], br_rec_id_i);
          assign rdiff_c = (j_head_seq_t[th] + JSEQ_W'(j_len_t[th])) - ckpt_j_seq[rslot_c];
          assign rec_squash_cnt_t_c[th] = (rdiff_c <= JSEQ_W'(j_len_t[th]))
                                          ? J_HLEN_W'(rdiff_c) : j_len_t[th];
          assign rec_alive_t_c[th] = ckpt_alive_mask[rslot_c];
          for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_rm_i
            assign rec_spec_map_t_c[th][a] = ckpt_spec_map[rslot_c][a];
            assign rec_spec_gen_t_c[th][a] = ckpt_spec_gen[rslot_c][a];
          end
          for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_rm_f
            assign rec_spec_map_fp_t_c[th][a] = ckpt_spec_map_fp[rslot_c][a];
            assign rec_spec_gen_fp_t_c[th][a] = ckpt_spec_gen_fp[rslot_c][a];
          end
        end
      end else begin : g_smt_p1_no_br_ckpt
        assign j_head_seq_t[0]       = '0;
        assign j_head_seq_t[1]       = '0;
        assign rec_squash_cnt_t_c[0] = '0;
        assign rec_squash_cnt_t_c[1] = '0;
        assign rec_alive_t_c[0]      = '0;
        assign rec_alive_t_c[1]      = '0;
        for (genvar th = 0; th < 2; th++) begin : g_zth
          for (genvar a = 0; a < INT_ARCH_REGS; a++) begin : g_za_i
            assign rec_spec_map_t_c[th][a] = '0;
            assign rec_spec_gen_t_c[th][a] = '0;
          end
          for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_za_f
            assign rec_spec_map_fp_t_c[th][a] = '0;
            assign rec_spec_gen_fp_t_c[th][a] = '0;
          end
        end
      end
    end

    // Shared bulk payload FFs (`gen`), `wb_gen` guard, and `u_undo_gen`
    always_ff @(posedge clk) begin : smt_gen_ff
      if (!rst) begin
        for (int unsigned t = 0; t < REN_ENTRIES; t++) gen[t] <= gen_q[t];
      end
    end

    if (EFF_GEN_W < REN_GEN_W) begin : g_smt_wb_gen_guard
      logic [REN_ENTRIES-1:0] wb_ever_q;
      logic [EFF_GEN_W-1:0]   wb_gen_q [REN_ENTRIES];
      always_ff @(posedge clk) begin : smt_wbever_ff
        if (rst) wb_ever_q <= '0;
        else     wb_ever_q <= wb_ever_q | wb_set_mask_c;
      end
      always_ff @(posedge clk) begin : smt_wbgen_ff
        if (!rst) begin
          for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
            if (wb_set_mask_c[t]) wb_gen_q[t] <= gen[t];
          end
        end
      end
      assign wb_ever_c = wb_ever_q;
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_smt_wbg_rd
        assign wb_gen_c[t] = wb_gen_q[t];
      end
    end else begin : g_smt_no_wb_gen_guard
      assign wb_ever_c = '0;
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_smt_wbg_z
        assign wb_gen_c[t] = '0;
      end
    end

    if (KEEP_UNDO_GEN) begin : g_smt_undo_gen_ff
      logic [EFF_GEN_W-1:0] u_prev_gen [REN_ENTRIES];
      always_ff @(posedge clk) begin : smt_uprev_gen_ff
        if (!rst) begin
          for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
            if (u_cap_mask_c[t]) u_prev_gen[t] <= gen_valid[t] ? gen[t] : '0;
          end
        end
      end
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_smt_ug_rd
        assign u_undo_gen_c[t] = u_prev_valid[t] ? u_prev_gen[t] : '0;
      end
    end else begin : g_smt_undo_gen_dec
      for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_smt_ug_dec
        logic [EFF_GEN_W-1:0] g_dec1_c;
        logic                 did_skip_c;
        assign g_dec1_c   = gen[t] - EFF_GEN_W'(1);
        assign did_skip_c = (EFF_GEN_W < REN_GEN_W) && !u_prev_wb[t] &&
                            wb_ever_c[t] && (g_dec1_c == wb_gen_c[t]);
        assign u_undo_gen_c[t] = u_prev_valid[t]
                                 ? (did_skip_c ? (gen[t] - EFF_GEN_W'(2)) : g_dec1_c) : '0;
      end
    end

    always_ff @(posedge clk) begin : smt_state_ff
      if (rst) begin
        for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
          // Thread 0: x0 -> 0, x1.. -> 1..INT_ARCH_REGS-1; Thread 1: x0 -> 0, x1.. -> INT_ARCH_REGS..INIT_OWNED_N-1
          spec_map_t[0][a]    <= REN_TAG_W'(a);
          cmt_map_t[0][a]     <= REN_TAG_W'(a);
          spec_map_t[1][a]    <= (a == 0) ? '0 : REN_TAG_W'((INT_ARCH_REGS - 1) + a);
          cmt_map_t[1][a]     <= (a == 0) ? '0 : REN_TAG_W'((INT_ARCH_REGS - 1) + a);
          spec_gen_t[0][a]    <= '0; cmt_gen_t[0][a]    <= '0;
          spec_gen_t[1][a]    <= '0; cmt_gen_t[1][a]    <= '0;
        end
        for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
          spec_map_fp_t[0][a] <= '0; cmt_map_fp_t[0][a] <= '0;
          spec_map_fp_t[1][a] <= '0; cmt_map_fp_t[1][a] <= '0;
          spec_gen_fp_t[0][a] <= '0; cmt_gen_fp_t[0][a] <= '0;
          spec_gen_fp_t[1][a] <= '0; cmt_gen_fp_t[1][a] <= '0;
        end
        for (int unsigned t = 0; t < REN_ENTRIES; t++) begin
          free_bits[t]      <= (t >= INIT_OWNED_N);
          cmt_owned_t[0][t] <= (t < INT_ARCH_REGS);
          cmt_owned_t[1][t] <= (t == 0) || ((t >= INT_ARCH_REGS) && (t < INIT_OWNED_N));
          tag_tid[t]        <= (t >= INT_ARCH_REGS) && (t < INIT_OWNED_N);
        end
        gen_valid <= '0; wb_done <= '0;
        u_live <= '0; u_prev_valid <= '0; u_prev_wb <= '0;
        alloc_ptr <= REN_TAG_W'(INIT_OWNED_N);
        j_head_t[0] <= '0; j_head_t[1] <= '0;
        j_len_t[0]  <= '0; j_len_t[1]  <= '0;
        j_overflow_t <= 2'b00;
        ckpt_seen_t  <= 2'b00;
        ckpt_at_boundary_t <= 2'b00;
      end else begin
        for (int unsigned th = 0; th < 2; th++) begin
          for (int unsigned a = 0; a < INT_ARCH_REGS; a++) begin
            spec_map_t[th][a]    <= spec_map_t_q[th][a];    spec_gen_t[th][a]    <= spec_gen_t_q[th][a];
            cmt_map_t[th][a]     <= cmt_map_t_q[th][a];     cmt_gen_t[th][a]     <= cmt_gen_t_q[th][a];
          end
          for (int unsigned a = 0; a < REN_ARCH_REGS; a++) begin
            spec_map_fp_t[th][a] <= spec_map_fp_t_q[th][a]; spec_gen_fp_t[th][a] <= spec_gen_fp_t_q[th][a];
            cmt_map_fp_t[th][a]  <= cmt_map_fp_t_q[th][a];  cmt_gen_fp_t[th][a]  <= cmt_gen_fp_t_q[th][a];
          end
          cmt_owned_t[th] <= cmt_owned_t_q[th];
          j_head_t[th]    <= j_head_t_q[th];
          j_len_t[th]     <= j_len_t_q[th];
          j_overflow_t[th] <= j_overflow_t_q[th];
          if (flush_t_c[th]) begin
            ckpt_seen_t[th]        <= 1'b1;
            ckpt_at_boundary_t[th] <= 1'b1;
          end else if (ckpt_valid && !squash_t_c[th] && (recover_all_i || (rect_c == th[0]))) begin
            ckpt_seen_t[th]        <= 1'b1;
            ckpt_at_boundary_t[th] <= spec_eq_cmt_t_c[th];
          end
        end
        free_bits    <= free_q;
        tag_tid      <= tag_tid_q;
        gen_valid    <= genv_q;
        wb_done      <= wbd_q;
        u_live       <= u_live_q;
        u_prev_valid <= (u_prev_valid & ~u_cap_mask_c) | (gen_valid & u_cap_mask_c);
        u_prev_wb    <= (u_prev_wb    & ~u_cap_mask_c) | (wb_done   & u_cap_mask_c);
        alloc_ptr    <= alloc_ptr_q;
      end
    end

    // Debug outputs selected by `dbg_tid_i` (0 = Thread 0 RAT, 1 = Thread 1 RAT)
    assign dbg_free_mask = free_bits;
    assign dbg_gen_valid = gen_valid;
    assign dbg_wb_done   = wb_done;
    assign dbg_j_len     = REN_JLEN_W'(j_len_t[dbgt_c]);
    for (genvar t = 0; t < REN_ENTRIES; t++) begin : g_smt_dbg_gen
      assign dbg_tag_gen[t*REN_GEN_W +: REN_GEN_W] = zext_gen(gen[t]);
    end
    for (genvar a = 0; a < REN_ARCH_REGS; a++) begin : g_smt_dbg_map
      assign dbg_spec_map[a*MAP_W +: MAP_W]    = {zext_gen(spec_gen_t[dbgt_c][a]),    spec_map_t[dbgt_c][a]};
      assign dbg_cmt_map[a*MAP_W +: MAP_W]     = {zext_gen(cmt_gen_t[dbgt_c][a]),     cmt_map_t[dbgt_c][a]};
      assign dbg_spec_map_fp[a*MAP_W +: MAP_W] = {zext_gen(spec_gen_fp_t[dbgt_c][a]), spec_map_fp_t[dbgt_c][a]};
      assign dbg_cmt_map_fp[a*MAP_W +: MAP_W]  = {zext_gen(cmt_gen_fp_t[dbgt_c][a]),  cmt_map_fp_t[dbgt_c][a]};
    end
    if (EXT_ARCH_REGS > 0) begin : g_smt_dbg_ext
      for (genvar ea = 0; ea < EXT_ARCH_REGS; ea++) begin : g_smt_dbg_map_ext
        assign dbg_spec_map_ext[ea*MAP_W +: MAP_W] = {zext_gen(spec_gen_t[dbgt_c][REN_ARCH_REGS + ea]), spec_map_t[dbgt_c][REN_ARCH_REGS + ea]};
        assign dbg_cmt_map_ext[ea*MAP_W +: MAP_W]  = {zext_gen(cmt_gen_t[dbgt_c][REN_ARCH_REGS + ea]),  cmt_map_t[dbgt_c][REN_ARCH_REGS + ea]};
      end
    end else begin : g_smt_no_dbg_ext
      assign dbg_spec_map_ext = '0;
      assign dbg_cmt_map_ext  = '0;
    end
  end
endmodule : mosaic_rename
`resetall
`default_nettype wire
