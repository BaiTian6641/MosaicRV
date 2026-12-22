// SPDX-License-Identifier: Apache-2.0
// mosaic_rename_st_pipe1 -- Extracted rename engine submodule from mosaic_rename.sv

`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_rename_st_pipe1 #(
    /* verilator lint_off UNUSEDPARAM */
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
    localparam int unsigned CKPT_ID_W = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned CKPT_N = (NUM_BR_CKPT > 0) ? NUM_BR_CKPT : 1,
    localparam int unsigned JIDX_W = (REN_ROB <= 1) ? 1 : $clog2(REN_ROB),
    localparam int unsigned EFF_GEN_W = (INT_GEN_W < 1) ? 1 : ((INT_GEN_W > REN_GEN_W) ? REN_GEN_W : INT_GEN_W),
    localparam int unsigned JSEQ_W = REN_JLEN_W + 2
    /* verilator lint_on UNUSEDPARAM */
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [REN_BANK_W-1:0]               alloc_bias_bank [0:LANES-1],
    input  logic                                alloc_bias_en,
    input  logic                                alloc_blocked,
    input  logic                                alloc_is_fp [0:LANES-1],
    input  logic [LANES-1:0]                    alloc_mv_en_i,
    input  logic [REN_TAG_W-1:0]                alloc_ptr,
    input  logic [4:0]                          alloc_rd [0:LANES-1],
    input  logic [INT_ARCH_W-1:0]               alloc_rd_eff [0:LANES-1],
    input  logic                                alloc_req [0:LANES-1],
    input  logic [LANES-1:0]                    alloc_zero_idiom_i,
    input  logic [LANES*CKPT_ID_W-1:0]          br_ckpt_id_i,
    input  logic [LANES-1:0]                    br_ckpt_take_i,
    input  logic                                br_rec_eff,
    input  logic [CKPT_ID_W-1:0]                br_rec_id_i,
    input  logic                                clk,
    input  logic [EFF_GEN_W-1:0]                cmt_gen [INT_ARCH_REGS],
    input  logic [EFF_GEN_W-1:0]                cmt_gen_fp [REN_ARCH_REGS],
    input  logic [REN_TAG_W-1:0]                cmt_map [INT_ARCH_REGS],
    input  logic [REN_TAG_W-1:0]                cmt_map_fp [REN_ARCH_REGS],
    input  logic [REN_ENTRIES-1:0]              cmt_owned,
    input  logic [REN_GEN_W-1:0]                commit_gen [0:COMMIT_LANES-1],
    input  logic                                commit_is_fp [0:COMMIT_LANES-1],
    input  logic [4:0]                          commit_rd [0:COMMIT_LANES-1],
    input  logic [INT_ARCH_W-1:0]               commit_rd_eff [0:COMMIT_LANES-1],
    input  logic [COMMIT_LANES-1:0]             commit_swap_x2_e6_i,
    input  logic [REN_TAG_W-1:0]                commit_tag [0:COMMIT_LANES-1],
    input  logic                                commit_valid [0:COMMIT_LANES-1],
    input  logic                                flush_restore,
    input  logic                                free_accepted,
    input  logic [REN_ENTRIES-1:0]              free_bits,
    input  logic [REN_TAG_W-1:0]                free_tag,
    input  logic [EFF_GEN_W-1:0]                gen [REN_ENTRIES],
    input  logic [EFF_GEN_W-1:0]                gen_next_c [REN_ENTRIES],
    input  logic [REN_ENTRIES-1:0]              gen_valid,
    input  logic                                j_empty_now,
    input  logic [JIDX_W-1:0]                   j_head,
    input  logic [REN_JLEN_W-1:0]               j_len,
    input  logic                                j_overflow,
    input  logic [INT_ARCH_W-1:0]               mv_src_eff [0:LANES-1],
    input  logic [INT_ARCH_W-1:0]               rs_addr_eff [0:3*LANES-1],
    input  logic                                rs_is_fp [0:3*LANES-1],
    input  logic                                rst,
    input  logic                                s1_fire_i,
    input  logic                                s2_ready_i,
    input  logic [EFF_GEN_W-1:0]                spec_gen [INT_ARCH_REGS],
    input  logic [EFF_GEN_W-1:0]                spec_gen_fp [REN_ARCH_REGS],
    input  logic [REN_TAG_W-1:0]                spec_map [INT_ARCH_REGS],
    input  logic [REN_TAG_W-1:0]                spec_map_fp [REN_ARCH_REGS],
    input  logic                                squash_accepted,
    input  logic [LANES-1:0]                    swap_x2_e6_i,
    input  logic [REN_ENTRIES-1:0]              u_live,
    input  logic [REN_ENTRIES-1:0]              u_prev_valid,
    input  logic [REN_ENTRIES-1:0]              u_prev_wb,
    input  logic [EFF_GEN_W-1:0]                u_undo_gen_c [REN_ENTRIES],
    input  logic [REN_ENTRIES-1:0]              wb_done,
    input  logic [REN_ENTRIES-1:0]              wb_set_mask_c,
    output logic                                alloc_accepted [0:LANES-1],
    output logic                                alloc_exhausted [0:LANES-1],
    output logic                                alloc_is_x0 [0:LANES-1],
    output logic [REN_GEN_W-1:0]                alloc_new_gen [0:LANES-1],
    output logic [REN_TAG_W-1:0]                alloc_new_tag [0:LANES-1],
    output logic                                alloc_new_valid [0:LANES-1],
    output logic [REN_GEN_W-1:0]                alloc_old_gen [0:LANES-1],
    output logic [REN_TAG_W-1:0]                alloc_old_tag [0:LANES-1],
    output logic                                alloc_old_valid [0:LANES-1],
    output logic [REN_TAG_W-1:0]                alloc_ptr_q,
    output logic                                alloc_squashed [0:LANES-1],
    output logic [EFF_GEN_W-1:0]                cmt_gen_fp_q [REN_ARCH_REGS],
    output logic [EFF_GEN_W-1:0]                cmt_gen_q [INT_ARCH_REGS],
    output logic [REN_TAG_W-1:0]                cmt_map_fp_q [REN_ARCH_REGS],
    output logic [REN_TAG_W-1:0]                cmt_map_q [INT_ARCH_REGS],
    output logic [REN_ENTRIES-1:0]              cmt_owned_q,
    output logic                                commit_accepted [0:COMMIT_LANES-1],
    output logic                                commit_x0_dropped [0:COMMIT_LANES-1],
    output logic [REN_TAG_W:0]                  free_count,
    output logic [REN_ENTRIES-1:0]              free_q,
    output logic [EFF_GEN_W-1:0]                gen_q [REN_ENTRIES],
    output logic [REN_ENTRIES-1:0]              genv_q,
    output logic [JIDX_W-1:0]                   j_head_q,
    output logic [JSEQ_W-1:0]                   j_head_seq,
    output logic [JSEQ_W-1:0]                   j_head_seq_q,
    output logic [REN_JLEN_W-1:0]               j_len_q,
    output logic                                j_overflow_q,
    output logic [REN_JLEN_W-1:0]               journal_free_count,
    output logic                                rs_bypass [0:3*LANES-1],
    output logic [REN_GEN_W-1:0]                rs_gen [0:3*LANES-1],
    output logic                                rs_is_x0 [0:3*LANES-1],
    output logic                                rs_ready [0:3*LANES-1],
    output logic [REN_TAG_W-1:0]                rs_tag [0:3*LANES-1],
    output logic [REN_ENTRIES-1:0]              s1_inflight_mask_c,
    output logic [REN_ENTRIES-1:0]              same_cycle_free_c,
    output logic [EFF_GEN_W-1:0]                spec_gen_fp_q [REN_ARCH_REGS],
    output logic [EFF_GEN_W-1:0]                spec_gen_q [INT_ARCH_REGS],
    output logic [REN_TAG_W-1:0]                spec_map_fp_q [REN_ARCH_REGS],
    output logic [REN_TAG_W-1:0]                spec_map_q [INT_ARCH_REGS],
    output logic [REN_ENTRIES-1:0]              u_cap_mask_c,
    output logic [REN_ENTRIES-1:0]              u_live_base,
    output logic [REN_ENTRIES-1:0]              u_live_q,
    output logic [REN_ENTRIES-1:0]              wbd_q
    /* verilator lint_on UNUSEDSIGNAL */
);
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned ROW_W = (REN_ENTRIES / REN_BANKS <= 1) ? 1 : $clog2(REN_ENTRIES / REN_BANKS);
  localparam int unsigned MAP_W = REN_TAG_W + REN_GEN_W;
  localparam int unsigned IMAP_W = REN_TAG_W + EFF_GEN_W;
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

/* verilator lint_off UNUSEDPARAM */
`ifdef MOSAIC_RENAME_MUTANT_SMT_FLUSH_LEAKS_SIBLING
  localparam bit REN_ISOLATE_TID = 1'b0;
`else
  localparam bit REN_ISOLATE_TID = 1'b1;
`endif
/* verilator lint_on UNUSEDPARAM */
  /* verilator lint_on UNUSEDPARAM */

`include "mosaic_rename_helpers.svh"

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

endmodule : mosaic_rename_st_pipe1
`resetall
`default_nettype wire
