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
    parameter int unsigned INT_GEN_W = PIPE_RENAME ? 3 : mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
    parameter bit KEEP_UNDO_GEN = !PIPE_RENAME,
    parameter int unsigned NUM_THREADS = 1,
    parameter int unsigned EXT_ARCH_REGS = 0,
    localparam int unsigned REN_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES,
    localparam int unsigned REN_TAG_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
    localparam int unsigned REN_GEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W,
    localparam int unsigned REN_BANKS = mosaic_cfg_pkg::MOSAIC_PRF_BANKS,
    localparam int unsigned REN_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W,
    localparam int unsigned REN_ARCH_REGS = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS,
    localparam int unsigned REN_ROB = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned REN_JLEN_W = $clog2(REN_ROB + 1),
    localparam int unsigned INT_ARCH_REGS = REN_ARCH_REGS + EXT_ARCH_REGS,
    localparam int unsigned INT_ARCH_W = (INT_ARCH_REGS <= 32) ? 5 : $clog2(INT_ARCH_REGS),
    localparam int unsigned EXT_DBG_N = (EXT_ARCH_REGS > 0) ? EXT_ARCH_REGS : 1,
    localparam int unsigned TID_W = (NUM_THREADS <= 1) ? 1 : $clog2(NUM_THREADS),
    localparam int unsigned EWB_N = (EXTRA_WB > 0) ? EXTRA_WB : 1,
    /* verilator lint_off UNUSEDPARAM */
    localparam int unsigned CKPT_ID_W = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned CKPT_N = (NUM_BR_CKPT > 0) ? NUM_BR_CKPT : 1
    /* verilator lint_on UNUSEDPARAM */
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
  /* verilator lint_off UNUSEDPARAM */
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

/* verilator lint_off UNUSEDPARAM */
`ifdef MOSAIC_RENAME_MUTANT_SMT_FLUSH_LEAKS_SIBLING
  localparam bit REN_ISOLATE_TID = 1'b0;
`else
  localparam bit REN_ISOLATE_TID = 1'b1;
`endif
/* verilator lint_on UNUSEDPARAM */

  // Negative-control mutant defines (active in mosaic_rename.sv and extracted
  // engine submodules mosaic_rename_st_pipe0 / mosaic_rename_st_pipe1 / mosaic_rename_smt):
  //   MOSAIC_RENAME_MUTANT_BIAS_ARCH
  //   MOSAIC_RENAME_MUTANT_BIAS_DEADLOCK
  //   MOSAIC_RENAME_MUTANT_BIAS_UNRELEASED
  //   MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE
  //   MOSAIC_RENAME_MUTANT_CKPT_ALLOC_LEAK
  //   MOSAIC_RENAME_MUTANT_FLUSH_NO_FREE
  //   MOSAIC_RENAME_MUTANT_FLUSH_NO_SPEC
  //   MOSAIC_RENAME_MUTANT_GROUP2_ONLY
  //   MOSAIC_RENAME_MUTANT_JOURNAL_NO_RETIRE_FREE
  //   MOSAIC_RENAME_MUTANT_NONATOMIC_GROUP
  //   MOSAIC_RENAME_MUTANT_NO_BOUNDARY_CHECK
  //   MOSAIC_RENAME_MUTANT_NO_BYPASS
  //   MOSAIC_RENAME_MUTANT_NO_BYPASS_LANE3
  //   MOSAIC_RENAME_MUTANT_NO_DOUBLE_FREE_CHECK
  //   MOSAIC_RENAME_MUTANT_NO_DUP_WB_GUARD
  //   MOSAIC_RENAME_MUTANT_NO_EXHAUST_CHECK
  //   MOSAIC_RENAME_MUTANT_NO_FREE_RESTORE
  //   MOSAIC_RENAME_MUTANT_NO_GEN_CHECK
  //   MOSAIC_RENAME_MUTANT_SAME_TAG_LANE1
  //   MOSAIC_RENAME_MUTANT_SMT_FLUSH_LEAKS_SIBLING
  //   MOSAIC_RENAME_MUTANT_WAW_COMMIT2_PRE_MAP
  //   MOSAIC_RENAME_MUTANT_WAW_OLD_FROM_MAP
  //   MOSAIC_RENAME_MUTANT_X0_ALLOC

`include "mosaic_rename_helpers.svh"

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
  /* verilator lint_off UNUSEDSIGNAL */
  logic [REN_ENTRIES-1:0] u_live, u_live_base, u_live_q;
  /* verilator lint_on UNUSEDSIGNAL */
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
  /* verilator lint_off UNUSEDSIGNAL */
  logic [REN_ENTRIES-1:0] same_cycle_free_c;
  /* verilator lint_on UNUSEDSIGNAL */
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
    mosaic_rename_st_pipe0 #(
      .LANES          (LANES),
      .COMMIT_LANES   (COMMIT_LANES),
      .EXTRA_WB       (EXTRA_WB),
      .NUM_BR_CKPT    (NUM_BR_CKPT),
      .PIPE_RENAME    (PIPE_RENAME),
      .DUAL_DST_MODE  (DUAL_DST_MODE),
      .EMIT_ALLOC_OLD (EMIT_ALLOC_OLD),
      .INT_GEN_W      (INT_GEN_W),
      .KEEP_UNDO_GEN  (KEEP_UNDO_GEN),
      .NUM_THREADS    (NUM_THREADS),
      .EXT_ARCH_REGS  (EXT_ARCH_REGS)
    ) u_pipe0 (
      .alloc_bias_bank              (alloc_bias_bank),
      .alloc_bias_en                (alloc_bias_en),
      .alloc_bias_mod_en_i          (alloc_bias_mod_en_i),
      .alloc_blocked                (alloc_blocked),
      .alloc_is_fp                  (alloc_is_fp),
      .alloc_mv_en_i                (alloc_mv_en_i),
      .alloc_ptr                    (alloc_ptr),
      .alloc_rd                     (alloc_rd),
      .alloc_rd_eff                 (alloc_rd_eff),
      .alloc_req                    (alloc_req),
      .alloc_zero_idiom_i           (alloc_zero_idiom_i),
      .br_ckpt_id_i                 (br_ckpt_id_i),
      .br_ckpt_take_i               (br_ckpt_take_i),
      .br_rec_eff                   (br_rec_eff),
      .br_rec_id_i                  (br_rec_id_i),
      .ckpt_valid                   (ckpt_valid),
      .clk                          (clk),
      .cmt_gen                      (cmt_gen),
      .cmt_gen_fp                   (cmt_gen_fp),
      .cmt_map                      (cmt_map),
      .cmt_map_fp                   (cmt_map_fp),
      .cmt_owned                    (cmt_owned),
      .commit_gen                   (commit_gen),
      .commit_is_fp                 (commit_is_fp),
      .commit_rd                    (commit_rd),
      .commit_rd_eff                (commit_rd_eff),
      .commit_swap_x2_e6_i          (commit_swap_x2_e6_i),
      .commit_tag                   (commit_tag),
      .commit_valid                 (commit_valid),
      .flush_restore                (flush_restore),
      .free_accepted                (free_accepted),
      .free_bits                    (free_bits),
      .free_tag                     (free_tag),
      .gen                          (gen),
      .gen_next_c                   (gen_next_c),
      .gen_valid                    (gen_valid),
      .j_empty_now                  (j_empty_now),
      .j_head                       (j_head),
      .j_len                        (j_len),
      .j_overflow                   (j_overflow),
      .mv_src_eff                   (mv_src_eff),
      .rs_addr                      (rs_addr),
      .rs_addr_eff                  (rs_addr_eff),
      .rs_is_fp                     (rs_is_fp),
      .rst                          (rst),
      .spec_gen                     (spec_gen),
      .spec_gen_fp                  (spec_gen_fp),
      .spec_map                     (spec_map),
      .spec_map_fp                  (spec_map_fp),
      .squash_accepted              (squash_accepted),
      .swap_x2_e6_i                 (swap_x2_e6_i),
      .u_live                       (u_live),
      .u_prev_valid                 (u_prev_valid),
      .u_prev_wb                    (u_prev_wb),
      .u_undo_gen_c                 (u_undo_gen_c),
      .wb_done                      (wb_done),
      .wb_set_mask_c                (wb_set_mask_c),
      .alloc_accepted               (alloc_accepted),
      .alloc_exhausted              (alloc_exhausted),
      .alloc_is_x0                  (alloc_is_x0),
      .alloc_new_gen                (alloc_new_gen),
      .alloc_new_tag                (alloc_new_tag),
      .alloc_new_valid              (alloc_new_valid),
      .alloc_old_gen                (alloc_old_gen),
      .alloc_old_tag                (alloc_old_tag),
      .alloc_old_valid              (alloc_old_valid),
      .alloc_ptr_q                  (alloc_ptr_q),
      .alloc_squashed               (alloc_squashed),
      .cmt_gen_fp_q                 (cmt_gen_fp_q),
      .cmt_gen_q                    (cmt_gen_q),
      .cmt_map_fp_q                 (cmt_map_fp_q),
      .cmt_map_q                    (cmt_map_q),
      .cmt_owned_q                  (cmt_owned_q),
      .commit_accepted              (commit_accepted),
      .commit_x0_dropped            (commit_x0_dropped),
      .free_count                   (free_count),
      .free_q                       (free_q),
      .gen_q                        (gen_q),
      .genv_q                       (genv_q),
      .j_head_q                     (j_head_q),
      .j_head_seq                   (j_head_seq),
      .j_head_seq_q                 (j_head_seq_q),
      .j_len_q                      (j_len_q),
      .j_overflow_q                 (j_overflow_q),
      .journal_free_count           (journal_free_count),
      .rs_bypass                    (rs_bypass),
      .rs_gen                       (rs_gen),
      .rs_is_x0                     (rs_is_x0),
      .rs_ready                     (rs_ready),
      .rs_tag                       (rs_tag),
      .s1_inflight_mask_c           (s1_inflight_mask_c),
      .same_cycle_free_c            (same_cycle_free_c),
      .spec_gen_fp_q                (spec_gen_fp_q),
      .spec_gen_q                   (spec_gen_q),
      .spec_map_fp_q                (spec_map_fp_q),
      .spec_map_q                   (spec_map_q),
      .u_cap_mask_c                 (u_cap_mask_c),
      .u_live_base                  (u_live_base),
      .u_live_q                     (u_live_q),
      .wbd_q                        (wbd_q)
    );
  end else begin : g_pipe1
    mosaic_rename_st_pipe1 #(
      .LANES          (LANES),
      .COMMIT_LANES   (COMMIT_LANES),
      .EXTRA_WB       (EXTRA_WB),
      .NUM_BR_CKPT    (NUM_BR_CKPT),
      .PIPE_RENAME    (PIPE_RENAME),
      .DUAL_DST_MODE  (DUAL_DST_MODE),
      .EMIT_ALLOC_OLD (EMIT_ALLOC_OLD),
      .INT_GEN_W      (INT_GEN_W),
      .KEEP_UNDO_GEN  (KEEP_UNDO_GEN),
      .NUM_THREADS    (NUM_THREADS),
      .EXT_ARCH_REGS  (EXT_ARCH_REGS)
    ) u_pipe1 (
      .alloc_bias_bank              (alloc_bias_bank),
      .alloc_bias_en                (alloc_bias_en),
      .alloc_blocked                (alloc_blocked),
      .alloc_is_fp                  (alloc_is_fp),
      .alloc_mv_en_i                (alloc_mv_en_i),
      .alloc_ptr                    (alloc_ptr),
      .alloc_rd                     (alloc_rd),
      .alloc_rd_eff                 (alloc_rd_eff),
      .alloc_req                    (alloc_req),
      .alloc_zero_idiom_i           (alloc_zero_idiom_i),
      .br_ckpt_id_i                 (br_ckpt_id_i),
      .br_ckpt_take_i               (br_ckpt_take_i),
      .br_rec_eff                   (br_rec_eff),
      .br_rec_id_i                  (br_rec_id_i),
      .clk                          (clk),
      .cmt_gen                      (cmt_gen),
      .cmt_gen_fp                   (cmt_gen_fp),
      .cmt_map                      (cmt_map),
      .cmt_map_fp                   (cmt_map_fp),
      .cmt_owned                    (cmt_owned),
      .commit_gen                   (commit_gen),
      .commit_is_fp                 (commit_is_fp),
      .commit_rd                    (commit_rd),
      .commit_rd_eff                (commit_rd_eff),
      .commit_swap_x2_e6_i          (commit_swap_x2_e6_i),
      .commit_tag                   (commit_tag),
      .commit_valid                 (commit_valid),
      .flush_restore                (flush_restore),
      .free_accepted                (free_accepted),
      .free_bits                    (free_bits),
      .free_tag                     (free_tag),
      .gen                          (gen),
      .gen_next_c                   (gen_next_c),
      .gen_valid                    (gen_valid),
      .j_empty_now                  (j_empty_now),
      .j_head                       (j_head),
      .j_len                        (j_len),
      .j_overflow                   (j_overflow),
      .mv_src_eff                   (mv_src_eff),
      .rs_addr_eff                  (rs_addr_eff),
      .rs_is_fp                     (rs_is_fp),
      .rst                          (rst),
      .s1_fire_i                    (s1_fire_i),
      .s2_ready_i                   (s2_ready_i),
      .spec_gen                     (spec_gen),
      .spec_gen_fp                  (spec_gen_fp),
      .spec_map                     (spec_map),
      .spec_map_fp                  (spec_map_fp),
      .squash_accepted              (squash_accepted),
      .swap_x2_e6_i                 (swap_x2_e6_i),
      .u_live                       (u_live),
      .u_prev_valid                 (u_prev_valid),
      .u_prev_wb                    (u_prev_wb),
      .u_undo_gen_c                 (u_undo_gen_c),
      .wb_done                      (wb_done),
      .wb_set_mask_c                (wb_set_mask_c),
      .alloc_accepted               (alloc_accepted),
      .alloc_exhausted              (alloc_exhausted),
      .alloc_is_x0                  (alloc_is_x0),
      .alloc_new_gen                (alloc_new_gen),
      .alloc_new_tag                (alloc_new_tag),
      .alloc_new_valid              (alloc_new_valid),
      .alloc_old_gen                (alloc_old_gen),
      .alloc_old_tag                (alloc_old_tag),
      .alloc_old_valid              (alloc_old_valid),
      .alloc_ptr_q                  (alloc_ptr_q),
      .alloc_squashed               (alloc_squashed),
      .cmt_gen_fp_q                 (cmt_gen_fp_q),
      .cmt_gen_q                    (cmt_gen_q),
      .cmt_map_fp_q                 (cmt_map_fp_q),
      .cmt_map_q                    (cmt_map_q),
      .cmt_owned_q                  (cmt_owned_q),
      .commit_accepted              (commit_accepted),
      .commit_x0_dropped            (commit_x0_dropped),
      .free_count                   (free_count),
      .free_q                       (free_q),
      .gen_q                        (gen_q),
      .genv_q                       (genv_q),
      .j_head_q                     (j_head_q),
      .j_head_seq                   (j_head_seq),
      .j_head_seq_q                 (j_head_seq_q),
      .j_len_q                      (j_len_q),
      .j_overflow_q                 (j_overflow_q),
      .journal_free_count           (journal_free_count),
      .rs_bypass                    (rs_bypass),
      .rs_gen                       (rs_gen),
      .rs_is_x0                     (rs_is_x0),
      .rs_ready                     (rs_ready),
      .rs_tag                       (rs_tag),
      .s1_inflight_mask_c           (s1_inflight_mask_c),
      .same_cycle_free_c            (same_cycle_free_c),
      .spec_gen_fp_q                (spec_gen_fp_q),
      .spec_gen_q                   (spec_gen_q),
      .spec_map_fp_q                (spec_map_fp_q),
      .spec_map_q                   (spec_map_q),
      .u_cap_mask_c                 (u_cap_mask_c),
      .u_live_base                  (u_live_base),
      .u_live_q                     (u_live_q),
      .wbd_q                        (wbd_q)
    );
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
    // Preserved hierarchical probe for formal/smt_tid_isolation.sv (u_ren.g_smt.tag_tid)
    /* verilator lint_off UNUSEDSIGNAL */
    logic [REN_ENTRIES-1:0] tag_tid;
    /* verilator lint_on UNUSEDSIGNAL */
    mosaic_rename_smt #(
      .LANES          (LANES),
      .COMMIT_LANES   (COMMIT_LANES),
      .EXTRA_WB       (EXTRA_WB),
      .NUM_BR_CKPT    (NUM_BR_CKPT),
      .PIPE_RENAME    (PIPE_RENAME),
      .DUAL_DST_MODE  (DUAL_DST_MODE),
      .EMIT_ALLOC_OLD (EMIT_ALLOC_OLD),
      .INT_GEN_W      (INT_GEN_W),
      .KEEP_UNDO_GEN  (KEEP_UNDO_GEN),
      .NUM_THREADS    (NUM_THREADS),
      .EXT_ARCH_REGS  (EXT_ARCH_REGS)
    ) u_smt (
      .alloc_bias_bank              (alloc_bias_bank),
      .alloc_bias_en                (alloc_bias_en),
      .alloc_bias_mod_en_i          (alloc_bias_mod_en_i),
      .alloc_is_fp                  (alloc_is_fp),
      .alloc_mv_en_i                (alloc_mv_en_i),
      .alloc_rd                     (alloc_rd),
      .alloc_rd_eff                 (alloc_rd_eff),
      .alloc_req                    (alloc_req),
      .alloc_tid_i                  (alloc_tid_i),
      .alloc_zero_idiom_i           (alloc_zero_idiom_i),
      .br_ckpt_id_i                 (br_ckpt_id_i),
      .br_ckpt_take_i               (br_ckpt_take_i),
      .br_rec_id_i                  (br_rec_id_i),
      .br_rec_valid_i               (br_rec_valid_i),
      .ckpt_valid                   (ckpt_valid),
      .clk                          (clk),
      .commit_gen                   (commit_gen),
      .commit_is_fp                 (commit_is_fp),
      .commit_rd                    (commit_rd),
      .commit_rd_eff                (commit_rd_eff),
      .commit_tag                   (commit_tag),
      .commit_valid                 (commit_valid),
      .dbg_tid_i                    (dbg_tid_i),
      .flush_restore                (flush_restore),
      .free_gen                     (free_gen),
      .free_tag                     (free_tag),
      .free_valid                   (free_valid),
      .mv_src_eff                   (mv_src_eff),
      .pflush_tid_i                 (pflush_tid_i),
      .recover_all_i                (recover_all_i),
      .recover_tid_i                (recover_tid_i),
      .ret_tid_i                    (ret_tid_i),
      .rs_addr                      (rs_addr),
      .rs_addr_eff                  (rs_addr_eff),
      .rs_is_fp                     (rs_is_fp),
      .rst                          (rst),
      .s1_fire_i                    (s1_fire_i),
      .s2_ready_i                   (s2_ready_i),
      .squash                       (squash),
      .wb1_gen                      (wb1_gen),
      .wb1_tag                      (wb1_tag),
      .wb1_valid                    (wb1_valid),
      .wb_gen                       (wb_gen),
      .wb_tag                       (wb_tag),
      .wb_valid                     (wb_valid),
      .wbx_gen                      (wbx_gen),
      .wbx_tag                      (wbx_tag),
      .wbx_valid                    (wbx_valid),
      .alloc_accepted               (alloc_accepted),
      .alloc_exhausted              (alloc_exhausted),
      .alloc_is_x0                  (alloc_is_x0),
      .alloc_new_gen                (alloc_new_gen),
      .alloc_new_tag                (alloc_new_tag),
      .alloc_new_valid              (alloc_new_valid),
      .alloc_old_gen                (alloc_old_gen),
      .alloc_old_tag                (alloc_old_tag),
      .alloc_old_valid              (alloc_old_valid),
      .alloc_squashed               (alloc_squashed),
      .ckpt_committed               (ckpt_committed),
      .commit_accepted              (commit_accepted),
      .commit_x0_dropped            (commit_x0_dropped),
      .dbg_cmt_map                  (dbg_cmt_map),
      .dbg_cmt_map_ext              (dbg_cmt_map_ext),
      .dbg_cmt_map_fp               (dbg_cmt_map_fp),
      .dbg_free_mask                (dbg_free_mask),
      .dbg_gen_valid                (dbg_gen_valid),
      .dbg_j_len                    (dbg_j_len),
      .dbg_spec_map                 (dbg_spec_map),
      .dbg_spec_map_ext             (dbg_spec_map_ext),
      .dbg_spec_map_fp              (dbg_spec_map_fp),
      .dbg_tag_gen                  (dbg_tag_gen),
      .dbg_wb_done                  (dbg_wb_done),
      .free_accepted                (free_accepted),
      .free_count                   (free_count),
      .free_double                  (free_double),
      .free_stale                   (free_stale),
      .journal_free_count           (journal_free_count),
      .journal_overflow             (journal_overflow),
      .rs_bypass                    (rs_bypass),
      .rs_gen                       (rs_gen),
      .rs_is_x0                     (rs_is_x0),
      .rs_ready                     (rs_ready),
      .rs_tag                       (rs_tag),
      .squash_accepted              (squash_accepted),
      .squash_not_committed         (squash_not_committed),
      .squash_underflow             (squash_underflow),
      .wb1_accepted                 (wb1_accepted),
      .wb1_duplicate                (wb1_duplicate),
      .wb1_stale                    (wb1_stale),
      .wb_accepted                  (wb_accepted),
      .wb_duplicate                 (wb_duplicate),
      .wb_stale                     (wb_stale),
      .wbx_accepted                 (wbx_accepted),
      .wbx_duplicate                (wbx_duplicate),
      .wbx_stale                    (wbx_stale),
      .tag_tid_o                    (tag_tid)
    );
  end
endmodule : mosaic_rename
`resetall
`default_nettype wire
