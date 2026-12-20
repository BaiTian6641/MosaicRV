// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_p4b_swap_ztso.sv -- W4 Chimera-Omni v3.1 Phase 4B Formal Proof
//
// Proves LIVE on unmodified `mosaic_rename.sv` (`EXT_ARCH_REGS=16`, BOTH
// `PIPE_RENAME=0` and `PIPE_RENAME=1`) and `mosaic_load_queue.sv`:
//
//   Part A (`EN_REN=1`): 1-Cycle Atomic `x2 <-> e6` Rename Stack Swap (Trap 3)
//     A1: Swap allocates ZERO physical tags (`alloc_new_valid==0`), decrements
//         `free_count` by 0, and leaves `alloc_old_valid==0`.
//     A2: Exact 1-cycle speculative permutation of `spec_map[2]` (`x2`) and
//         `spec_map[38]` (`e6`), including intra-bundle write-then-swap,
//         swap-then-write, and double-swap.
//     A3: Intra-bundle RAW forwarding sees swapped `{x2, e6}` in younger lanes.
//     A4: O(1) branch checkpoint capture & restore recovers BOTH `x2` and `e6`
//         bit-exact with ZERO leaked physical tags (`free_count` conserved!).
//     A5: Full `flush_restore` unwinds BOTH `x2` and `e6` back to
//         `{cmt_map[2], cmt_map[38]}` with exact freelist conservation.
//     A6: Atomic ROB commit of `commit_swap_x2_e6_i` permutes BOTH
//         `cmt_map[2]` and `cmt_map[38]` while freeing ZERO tags.
//     A7: Global tag conservation & disjointness: `x2` and `e6` tags are always
//         distinct, non-zero, and never marked free in `dbg_free_mask`.
//
//   Part B (`EN_LQ=1`): Per-Uop Fine-Grained Lockless `uop.ztso` + 66b I08 OOB
//     B1: `req_ztso_o` / `req2_ztso_o` preserve exact per-uop `alloc_ztso_i`.
//     B2: TSO Soundness -- an external snoop hitting an executed/completed
//         `uop.ztso == 1` load MUST assert `ztso_snoop_viol_valid_o` with a
//         `uop.ztso == 1` load ID.
//     B3: RVWMO Lockless Non-Interference -- co-resident `uop.ztso == 0` loads
//         are NEVER spuriously flagged or returned by `ztso_snoop_viol_valid_o`.
//     B4: 66-bit I08 OOB Load Fault Precision -- `alloc_oob_fault_i == 1`
//         NEVER issues a memory request and retires with `result_fault_o == 1`,
//         `result_cause_o == 64'd5` (`EXC_LOAD_ACCESS`), exact `tval == base`.
// ============================================================================
`default_nettype none
`include "mosaic_cfg_pkg.svh"

module w4_v31_p4b_swap_ztso #(
    parameter bit EN_REN   = 1'b1,
    parameter bit REN_PIPE = 1'b0,
    parameter bit EN_LQ    = 1'b0
) (
    input  logic        clk,
    input  logic        rst,

    // Part A: Rename Swap & Checkpoint Stimulus
    input  logic [1:0]  ren_alloc_req_i,
    input  logic [5:0]  ren_alloc_rd0_i,
    input  logic [5:0]  ren_alloc_rd1_i,
    input  logic [1:0]  ren_swap_i,
    input  logic [1:0]  ren_br_ckpt_take_i,
    input  logic [1:0]  ren_br_ckpt_id_i,
    input  logic        ren_br_rec_valid_i,
    input  logic        ren_br_rec_id_i,
    input  logic        ren_flush_i,
    input  logic        ren_commit_one_i,

    // Part B: Load Queue Per-Uop Ztso & OOB Stimulus
    input  logic        lq_alloc0_valid_i,
    input  logic        lq_alloc0_ztso_i,
    input  logic        lq_alloc0_oob_i,
    input  logic [63:0] lq_alloc0_base_i,
    input  logic        lq_alloc1_valid_i,
    input  logic        lq_alloc1_ztso_i,
    input  logic        lq_alloc1_oob_i,
    input  logic [63:0] lq_alloc1_base_i,
    input  logic        lq_req0_ready_i,
    input  logic        lq_req1_ready_i,
    input  logic        lq_rsp0_valid_i,
    input  logic        lq_rsp1_valid_i,
    input  logic        lq_res0_ready_i,
    input  logic        lq_res1_ready_i,
    input  logic        lq_snoop_valid_i,
    input  logic        lq_snoop_all_i,
    input  logic [63:0] lq_snoop_pa_i
);
  localparam int unsigned PRF_E   = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
  localparam int unsigned PRF_TW  = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
  localparam int unsigned ROB_E   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned ARCH_N  = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS;
  localparam int unsigned EXT_N   = 16;
  localparam int unsigned INT_N   = ARCH_N + EXT_N;
  localparam int unsigned MAP_W   = PRF_TW + PRF_TW;
  localparam int unsigned INIT_FREE = PRF_E - INT_N;

  logic past_valid_q;
  initial past_valid_q = 1'b0;
  always_ff @(posedge clk) begin
    past_valid_q <= 1'b1;
  end

  always_comb begin
    assume (rst == !past_valid_q);
  end

  // =========================================================================
  // Part A: LIVE `mosaic_rename` (`EXT_ARCH_REGS=16`, `PIPE_RENAME=REN_PIPE`)
  // =========================================================================
  generate
    if (EN_REN) begin : g_ren
      localparam int unsigned JLEN_W = $clog2(ROB_E + 1);
      localparam int unsigned BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
      localparam int unsigned ROB_DEPTH = 16;
      localparam int unsigned ROB_PTR_W = 4;

      // Restrict alloc rd to interesting subset (x0, x2, x3, e6=38, e7=39) for
      // fast solver convergence while exercising every x2/e6/other interaction.
      logic [5:0] rd_eff0_c, rd_eff1_c;
      always_comb begin
        case (ren_alloc_rd0_i[2:0])
          3'd0:    rd_eff0_c = 6'd0;
          3'd1:    rd_eff0_c = 6'd2;   // x2 (native SP)
          3'd2:    rd_eff0_c = 6'd3;   // normal x3
          3'd3:    rd_eff0_c = 6'd38;  // e6 (guest SP)
          default: rd_eff0_c = 6'd39;  // e7 (other ext reg)
        endcase
        case (ren_alloc_rd1_i[2:0])
          3'd0:    rd_eff1_c = 6'd0;
          3'd1:    rd_eff1_c = 6'd2;
          3'd2:    rd_eff1_c = 6'd3;
          3'd3:    rd_eff1_c = 6'd38;
          default: rd_eff1_c = 6'd39;
        endcase
      end

      // Shadow ROB tracks every accepted speculative op (alloc or swap) so
      // commits always present architecturally valid oldest ROB entries and
      // checkpoints record exact {x2, e6, rob_tail, free_count}.
      logic              srob_is_swap [0:ROB_DEPTH-1];
      logic [5:0]        srob_rd      [0:ROB_DEPTH-1];
      logic [PRF_TW-1:0] srob_tag     [0:ROB_DEPTH-1];
      logic [PRF_TW-1:0] srob_gen     [0:ROB_DEPTH-1];
      logic [ROB_PTR_W:0] srob_head_q, srob_tail_q;
      logic [ROB_PTR_W:0] srob_cnt_c;
      assign srob_cnt_c = srob_tail_q - srob_head_q;

      // Golden shadow RAT for x2 & e6 + checkpoints
      logic [PRF_TW-1:0] g_spec_x2_q, g_spec_e6_q;
      logic [PRF_TW-1:0] g_cmt_x2_q,  g_cmt_e6_q;
      logic [1:0]        g_ckpt_v_q;
      logic [PRF_TW-1:0] g_ckpt_x2_q   [0:1];
      logic [PRF_TW-1:0] g_ckpt_e6_q   [0:1];
      logic [ROB_PTR_W:0] g_ckpt_tail_q [0:1];
      // Track exact tag-delta (allocs - frees) relative to committed baseline
      logic [PRF_TW:0]   g_spec_allocs_q;
      logic [PRF_TW:0]   g_ckpt_allocs_q [0:1];

      // For REN_PIPE=1, Stage 1 latches requests for Stage 2 on next cycle;
      // keep a 1-cycle s1 shadow and keep s1 idle during commit/recover/flush
      // transitions only where architecturally legal.
      logic              p1_s1_v_q;
      logic [1:0]        p1_s1_req_q, p1_s1_swap_q;
      logic [5:0]        p1_s1_rd0_q, p1_s1_rd1_q;

      // Legal environment assumptions
      logic can_alloc_c, can_commit_c, do_rec_c, do_flush_c;
      assign do_flush_c   = ren_flush_i && !rst;
      assign do_rec_c     = !do_flush_c && ren_br_rec_valid_i && g_ckpt_v_q[ren_br_rec_id_i] && !rst;
      assign can_commit_c = !do_flush_c && !do_rec_c && (srob_cnt_c != 0) &&
                            (!REN_PIPE || !p1_s1_v_q);
      assign can_alloc_c  = !do_flush_c && !do_rec_c && (srob_cnt_c + 5'd2 <= 5'(ROB_DEPTH));

      logic       rn_areq [0:1];
      logic [4:0] rn_ard  [0:1];
      logic [1:0] rn_ard_ext;
      logic       rn_afp  [0:1];
      logic [1:0] rn_swap;
      logic [1:0] rn_br_take, rn_br_id;
      logic       rn_aacc [0:1], rn_aexh [0:1], rn_asq [0:1], rn_ax0 [0:1];
      logic       rn_anv  [0:1], rn_aov  [0:1];
      logic [PRF_TW-1:0] rn_ant [0:1], rn_ang [0:1], rn_aot [0:1], rn_aog [0:1];
      logic [BANK_W-1:0] rn_abk [0:1];
      logic [4:0] rn_rsa  [0:5];
      logic [5:0] rn_rsa_ext;
      logic       rn_rsfp [0:5];
      logic       rn_rsx0 [0:5], rn_rsr [0:5], rn_rsb [0:5];
      logic [PRF_TW-1:0] rn_rst [0:5], rn_rsg [0:5];
      logic       rn_w0a, rn_w0s, rn_w0d, rn_w1a, rn_w1s, rn_w1d;
      logic [0:0] rn_wxa, rn_wxs, rn_wxd;
      logic       rn_fa, rn_fs, rn_fd;
      logic       rn_cv [0:1], rn_cfp [0:1], rn_cacc [0:1], rn_cx0 [0:1];
      logic [4:0] rn_crd [0:1];
      logic [1:0] rn_crd_ext, rn_cswap;
      logic [PRF_TW-1:0] rn_ct [0:1], rn_cg [0:1];
      logic       rn_sqa, rn_squ, rn_sqnc, rn_ckc, rn_jovf;
      logic [PRF_TW:0] rn_fcnt;
      logic [JLEN_W-1:0] rn_jfcnt, rn_djlen;
      logic [PRF_E-1:0] rn_dfree, rn_dgv, rn_dwb;
      logic [PRF_E*PRF_TW-1:0] rn_dgen;
      logic [ARCH_N*MAP_W-1:0] rn_dspec, rn_dcmt, rn_dspec_fp, rn_dcmt_fp;
      logic [EXT_N*MAP_W-1:0]  rn_dspec_ext, rn_dcmt_ext;
      logic [1:0]              rn_cext_v;
      logic [1:0][2:0]         rn_cext_idx;
      logic [1:0][PRF_TW-1:0]  rn_cext_tag;

      // Lane 0 and Lane 1 alloc stimulus (swap has rd=0, no tag allocation)
      assign rn_areq[0]    = can_alloc_c && ren_alloc_req_i[0] && !ren_commit_one_i;
      assign rn_areq[1]    = can_alloc_c && ren_alloc_req_i[0] && ren_alloc_req_i[1] && !ren_commit_one_i;
      assign rn_swap[0]    = rn_areq[0] && ren_swap_i[0];
      assign rn_swap[1]    = rn_areq[1] && ren_swap_i[1];
      assign rn_ard[0]     = rn_swap[0] ? 5'd0 : rd_eff0_c[4:0];
      assign rn_ard_ext[0] = rn_swap[0] ? 1'b0 : rd_eff0_c[5];
      assign rn_ard[1]     = rn_swap[1] ? 5'd0 : rd_eff1_c[4:0];
      assign rn_ard_ext[1] = rn_swap[1] ? 1'b0 : rd_eff1_c[5];
      assign rn_afp[0]     = 1'b0;
      assign rn_afp[1]     = 1'b0;
      assign rn_abk[0]     = '0;
      assign rn_abk[1]     = '0;

      // Always read x2 (reg 2) on lane 1 rs0 and e6 (reg 38) on lane 1 rs1
      // to directly verify intra-bundle RAW forwarding across a lane-0 swap!
      for (genvar r = 0; r < 6; r++) begin : g_rs_setup
        assign rn_rsfp[r] = 1'b0;
        if (r == 3) begin : g_l1_x2
          assign rn_rsa[r]     = 5'd2;
          assign rn_rsa_ext[r] = 1'b0;
        end else if (r == 4) begin : g_l1_e6
          assign rn_rsa[r]     = 5'd6;
          assign rn_rsa_ext[r] = 1'b1;
        end else begin : g_other_rs
          assign rn_rsa[r]     = 5'd0;
          assign rn_rsa_ext[r] = 1'b0;
        end
      end

      // Branch checkpoint capture (at most 1 lane per cycle, aligned with S2 when PIPE_RENAME=1)
      assign rn_br_take[0] = REN_PIPE ? (p1_s1_v_q && p1_s1_req_q[0] && ren_br_ckpt_take_i[0] && !do_flush_c && !do_rec_c)
                                      : (rn_areq[0] && ren_br_ckpt_take_i[0]);
      assign rn_br_take[1] = REN_PIPE ? (p1_s1_v_q && p1_s1_req_q[1] && !ren_br_ckpt_take_i[0] && ren_br_ckpt_take_i[1] && !do_flush_c && !do_rec_c)
                                      : (rn_areq[1] && !ren_br_ckpt_take_i[0] && ren_br_ckpt_take_i[1]);
      assign rn_br_id      = ren_br_ckpt_id_i;

      // Commit at most 1 entry per cycle from shadow ROB head (cleanly tests
      // both normal alloc commits and atomic swap commits!)
      logic cmt_fire_c;
      logic [ROB_PTR_W-1:0] cmt_idx_c;
      assign cmt_fire_c    = can_commit_c && ren_commit_one_i;
      assign cmt_idx_c     = srob_head_q[ROB_PTR_W-1:0];
      assign rn_cv[0]      = cmt_fire_c && !srob_is_swap[cmt_idx_c];
      assign rn_cswap[0]   = cmt_fire_c &&  srob_is_swap[cmt_idx_c];
      assign rn_crd[0]     = srob_rd[cmt_idx_c][4:0];
      assign rn_crd_ext[0] = srob_rd[cmt_idx_c][5];
      assign rn_cfp[0]     = 1'b0;
      assign rn_ct[0]      = srob_tag[cmt_idx_c];
      assign rn_cg[0]      = srob_gen[cmt_idx_c];

      assign rn_cv[1]      = 1'b0;
      assign rn_cswap[1]   = 1'b0;
      assign rn_crd[1]     = 5'd0;
      assign rn_crd_ext[1] = 1'b0;
      assign rn_cfp[1]     = 1'b0;
      assign rn_ct[1]      = '0;
      assign rn_cg[1]      = '0;

      // Keep commit/alloc mutually exclusive with free-count pressure so
      // REN_PIPE=1 S2 commit-stage C1->C2 delayed free settles cleanly.
      logic [1:0] p1_cmt_pend_q;
      always_comb begin
        if (REN_PIPE && (p1_cmt_pend_q != 2'd0)) begin
          assume (!ren_br_rec_valid_i);
          assume (!ren_flush_i);
          assume (!ren_commit_one_i);
        end
        if (REN_PIPE && p1_s1_v_q) begin
          // Keep s1->s2 drain simple before branch recovery or flush
          assume (!ren_alloc_req_i[0]);
        end
      end

      mosaic_rename #(
          .LANES         (2),
          .COMMIT_LANES  (2),
          .EXTRA_WB      (0),
          .NUM_BR_CKPT   (2),
          .PIPE_RENAME   (REN_PIPE),
          .NUM_THREADS   (1),
          .EXT_ARCH_REGS (EXT_N)
      ) u_ren (
          .clk                     (clk),
          .rst                     (rst),
          .s1_fire_i               (1'b1),
          .s2_ready_i              (1'b1),
          .alloc_req               (rn_areq),
          .alloc_rd                (rn_ard),
          .alloc_is_fp             (rn_afp),
          .alloc_accepted          (rn_aacc),
          .alloc_exhausted         (rn_aexh),
          .alloc_squashed          (rn_asq),
          .alloc_is_x0             (rn_ax0),
          .alloc_new_valid         (rn_anv),
          .alloc_new_tag           (rn_ant),
          .alloc_new_gen           (rn_ang),
          .alloc_old_valid         (rn_aov),
          .alloc_old_tag           (rn_aot),
          .alloc_old_gen           (rn_aog),
          .alloc_bias_en           (1'b0),
          .alloc_bias_bank         (rn_abk),
          .rs_addr                 (rn_rsa),
          .rs_is_fp                (rn_rsfp),
          .rs_is_x0                (rn_rsx0),
          .rs_ready                (rn_rsr),
          .rs_bypass               (rn_rsb),
          .rs_tag                  (rn_rst),
          .rs_gen                  (rn_rsg),
          .wb_valid                (1'b0),
          .wb_tag                  ('0),
          .wb_gen                  ('0),
          .wb_accepted             (rn_w0a),
          .wb_stale                (rn_w0s),
          .wb_duplicate            (rn_w0d),
          .wb1_accepted            (rn_w1a),
          .wb1_stale               (rn_w1s),
          .wb1_duplicate           (rn_w1d),
          .wbx_accepted            (rn_wxa),
          .wbx_stale               (rn_wxs),
          .wbx_duplicate           (rn_wxd),
          .free_valid              (1'b0),
          .free_tag                ('0),
          .free_gen                ('0),
          .free_accepted           (rn_fa),
          .free_stale              (rn_fs),
          .free_double             (rn_fd),
          .commit_valid            (rn_cv),
          .commit_rd               (rn_crd),
          .commit_is_fp            (rn_cfp),
          .commit_tag              (rn_ct),
          .commit_gen              (rn_cg),
          .commit_accepted         (rn_cacc),
          .commit_x0_dropped       (rn_cx0),
          .ckpt_valid              (1'b0),
          .squash                  (1'b0),
          .flush_restore           (do_flush_c),
          .br_ckpt_take_i          (rn_br_take),
          .br_ckpt_id_i            (rn_br_id),
          .br_rec_valid_i          (do_rec_c),
          .br_rec_id_i             (ren_br_rec_id_i),
          .squash_accepted         (rn_sqa),
          .squash_underflow        (rn_squ),
          .squash_not_committed    (rn_sqnc),
          .ckpt_committed          (rn_ckc),
          .journal_overflow        (rn_jovf),
          .free_count              (rn_fcnt),
          .journal_free_count      (rn_jfcnt),
          .dbg_free_mask           (rn_dfree),
          .dbg_gen_valid           (rn_dgv),
          .dbg_wb_done             (rn_dwb),
          .dbg_tag_gen             (rn_dgen),
          .dbg_spec_map            (rn_dspec),
          .dbg_cmt_map             (rn_dcmt),
          .dbg_spec_map_fp         (rn_dspec_fp),
          .dbg_cmt_map_fp          (rn_dcmt_fp),
          .dbg_j_len               (rn_djlen),
          .alloc_rd_ext_i          (rn_ard_ext),
          .rs_addr_ext_i           (rn_rsa_ext),
          .commit_rd_ext_i         (rn_crd_ext),
          .swap_x2_e6_i            (rn_swap),
          .commit_swap_x2_e6_i     (rn_cswap),
          .commit_ext_persist_v_o  (rn_cext_v),
          .commit_ext_persist_idx_o(rn_cext_idx),
          .commit_ext_persist_tag_o(rn_cext_tag),
          .dbg_spec_map_ext        (rn_dspec_ext),
          .dbg_cmt_map_ext         (rn_dcmt_ext)
      );

      // Extract live architectural x2 (reg 2) & e6 (ext reg 6 = reg 38) tags
      logic [PRF_TW-1:0] dut_spec_x2_c, dut_spec_e6_c;
      logic [PRF_TW-1:0] dut_cmt_x2_c,  dut_cmt_e6_c;
      assign dut_spec_x2_c = rn_dspec[2 * MAP_W +: PRF_TW];
      assign dut_cmt_x2_c  = rn_dcmt[2 * MAP_W +: PRF_TW];
      assign dut_spec_e6_c = rn_dspec_ext[6 * MAP_W +: PRF_TW];
      assign dut_cmt_e6_c  = rn_dcmt_ext[6 * MAP_W +: PRF_TW];

      // Cycle-accurate shadow update for BOTH PIPE_RENAME=0 and PIPE_RENAME=1
      logic [1:0] eff_req_c, eff_swap_c;
      logic [5:0] eff_rd0_c, eff_rd1_c;
      assign eff_req_c  = REN_PIPE ? (p1_s1_v_q ? p1_s1_req_q  : 2'b00) : {rn_areq[1], rn_areq[0]};
      assign eff_swap_c = REN_PIPE ? (p1_s1_v_q ? p1_s1_swap_q : 2'b00) : rn_swap;
      assign eff_rd0_c  = REN_PIPE ? p1_s1_rd0_q : {rn_ard_ext[0], rn_ard[0]};
      assign eff_rd1_c  = REN_PIPE ? p1_s1_rd1_q : {rn_ard_ext[1], rn_ard[1]};

      always_ff @(posedge clk) begin
        if (rst) begin
          srob_head_q     <= '0;
          srob_tail_q     <= '0;
          g_spec_x2_q     <= PRF_TW'(2);
          g_spec_e6_q     <= PRF_TW'(38);
          g_cmt_x2_q      <= PRF_TW'(2);
          g_cmt_e6_q      <= PRF_TW'(38);
          g_ckpt_v_q      <= 2'b00;
          g_spec_allocs_q <= '0;
          p1_s1_v_q       <= 1'b0;
          p1_s1_req_q     <= 2'b00;
          p1_s1_swap_q    <= 2'b00;
          p1_s1_rd0_q     <= 6'd0;
          p1_s1_rd1_q     <= 6'd0;
          p1_cmt_pend_q   <= 2'd0;
        end else begin
          // Track C1->C2 1-cycle commit release pipeline in PIPE_RENAME=1
          p1_cmt_pend_q <= {p1_cmt_pend_q[0], (cmt_fire_c && rn_cv[0] && rn_cacc[0])};

          // Stage 1 shadow for PIPE_RENAME=1
          if (REN_PIPE) begin
            if (do_flush_c || do_rec_c) begin
              p1_s1_v_q    <= 1'b0;
              p1_s1_req_q  <= 2'b00;
              p1_s1_swap_q <= 2'b00;
            end else begin
              p1_s1_v_q    <= rn_areq[0];
              p1_s1_req_q  <= {rn_areq[1], rn_areq[0]};
              p1_s1_swap_q <= rn_swap;
              p1_s1_rd0_q  <= {rn_ard_ext[0], rn_ard[0]};
              p1_s1_rd1_q  <= {rn_ard_ext[1], rn_ard[1]};
            end
          end

          // Unified commit + flush/recover/alloc shadow update (no NBA clobber!)
          begin : b_shadow_step
            logic [PRF_TW-1:0]  nx2, ne6, tmp_s;
            logic [ROB_PTR_W:0] nhead, ntail;
            logic [PRF_TW:0]    nallocs;
            logic [1:0]         nckpt_v;
            logic [PRF_TW:0]    nckpt_allocs [0:1];
            nhead           = srob_head_q;
            ntail           = srob_tail_q;
            nx2             = g_spec_x2_q;
            ne6             = g_spec_e6_q;
            nallocs         = g_spec_allocs_q;
            nckpt_v         = g_ckpt_v_q;
            nckpt_allocs[0] = g_ckpt_allocs_q[0];
            nckpt_allocs[1] = g_ckpt_allocs_q[1];

            // Commit update (always oldest ROB entry; releases retired checkpoints)
            if (cmt_fire_c) begin
              nhead = srob_head_q + 1'b1;
              if (nckpt_v[0] && (g_ckpt_tail_q[0] == srob_head_q || g_ckpt_tail_q[0] == nhead)) nckpt_v[0] = 1'b0;
              if (nckpt_v[1] && (g_ckpt_tail_q[1] == srob_head_q || g_ckpt_tail_q[1] == nhead)) nckpt_v[1] = 1'b0;
              if (rn_cswap[0]) begin
                logic [PRF_TW-1:0] tmp_c;
                tmp_c      = g_cmt_x2_q;
                g_cmt_x2_q <= g_cmt_e6_q;
                g_cmt_e6_q <= tmp_c;
              end else if (rn_cv[0] && rn_cacc[0]) begin
                if (srob_rd[cmt_idx_c] == 6'd2)  g_cmt_x2_q <= srob_tag[cmt_idx_c];
                if (srob_rd[cmt_idx_c] == 6'd38) g_cmt_e6_q <= srob_tag[cmt_idx_c];
                if (srob_rd[cmt_idx_c] != 6'd0) begin
                  nallocs = nallocs - 1'b1;
                  if (nckpt_v[0]) nckpt_allocs[0] = nckpt_allocs[0] - 1'b1;
                  if (nckpt_v[1]) nckpt_allocs[1] = nckpt_allocs[1] - 1'b1;
                end
              end
            end

            // Flush / Branch Restore / Speculative Allocation & Swap
            if (do_flush_c) begin
              ntail   = nhead;
              nx2     = g_cmt_x2_q;
              ne6     = g_cmt_e6_q;
              nckpt_v = 2'b00;
              nallocs = '0;
            end else if (do_rec_c) begin
              ntail   = g_ckpt_tail_q[ren_br_rec_id_i];
              nx2     = g_ckpt_x2_q[ren_br_rec_id_i];
              ne6     = g_ckpt_e6_q[ren_br_rec_id_i];
              nallocs = nckpt_allocs[ren_br_rec_id_i];
              nckpt_v = 2'b00;
            end else begin
              // Lane 0
              if (eff_req_c[0] && rn_aacc[0]) begin
                if (eff_swap_c[0]) begin
                  tmp_s = nx2; nx2 = ne6; ne6 = tmp_s;
                  srob_is_swap[ntail[ROB_PTR_W-1:0]] <= 1'b1;
                  srob_rd[ntail[ROB_PTR_W-1:0]]      <= 6'd0;
                  srob_tag[ntail[ROB_PTR_W-1:0]]     <= '0;
                  srob_gen[ntail[ROB_PTR_W-1:0]]     <= '0;
                  ntail = ntail + 1'b1;
                end else if (rn_anv[0]) begin
                  if (eff_rd0_c == 6'd2)  nx2 = rn_ant[0];
                  if (eff_rd0_c == 6'd38) ne6 = rn_ant[0];
                  srob_is_swap[ntail[ROB_PTR_W-1:0]] <= 1'b0;
                  srob_rd[ntail[ROB_PTR_W-1:0]]      <= eff_rd0_c;
                  srob_tag[ntail[ROB_PTR_W-1:0]]     <= rn_ant[0];
                  srob_gen[ntail[ROB_PTR_W-1:0]]     <= rn_ang[0];
                  ntail   = ntail + 1'b1;
                  nallocs = nallocs + 1'b1;
                end
                if (rn_br_take[0]) begin
                  nckpt_v[rn_br_id[0]]           = 1'b1;
                  g_ckpt_x2_q[rn_br_id[0]]      <= nx2;
                  g_ckpt_e6_q[rn_br_id[0]]      <= ne6;
                  g_ckpt_tail_q[rn_br_id[0]]    <= ntail;
                  nckpt_allocs[rn_br_id[0]]      = nallocs;
                end
              end

              // Lane 1
              if (eff_req_c[1] && rn_aacc[1]) begin
                if (eff_swap_c[1]) begin
                  tmp_s = nx2; nx2 = ne6; ne6 = tmp_s;
                  srob_is_swap[ntail[ROB_PTR_W-1:0]] <= 1'b1;
                  srob_rd[ntail[ROB_PTR_W-1:0]]      <= 6'd0;
                  srob_tag[ntail[ROB_PTR_W-1:0]]     <= '0;
                  srob_gen[ntail[ROB_PTR_W-1:0]]     <= '0;
                  ntail = ntail + 1'b1;
                end else if (rn_anv[1]) begin
                  if (eff_rd1_c == 6'd2)  nx2 = rn_ant[1];
                  if (eff_rd1_c == 6'd38) ne6 = rn_ant[1];
                  srob_is_swap[ntail[ROB_PTR_W-1:0]] <= 1'b0;
                  srob_rd[ntail[ROB_PTR_W-1:0]]      <= eff_rd1_c;
                  srob_tag[ntail[ROB_PTR_W-1:0]]     <= rn_ant[1];
                  srob_gen[ntail[ROB_PTR_W-1:0]]     <= rn_ang[1];
                  ntail   = ntail + 1'b1;
                  nallocs = nallocs + 1'b1;
                end
                if (rn_br_take[1]) begin
                  nckpt_v[rn_br_id[1]]           = 1'b1;
                  g_ckpt_x2_q[rn_br_id[1]]      <= nx2;
                  g_ckpt_e6_q[rn_br_id[1]]      <= ne6;
                  g_ckpt_tail_q[rn_br_id[1]]    <= ntail;
                  nckpt_allocs[rn_br_id[1]]      = nallocs;
                end
              end
            end

            srob_head_q        <= nhead;
            srob_tail_q        <= ntail;
            g_spec_x2_q        <= nx2;
            g_spec_e6_q        <= ne6;
            g_spec_allocs_q    <= nallocs;
            g_ckpt_v_q         <= nckpt_v;
            g_ckpt_allocs_q[0] <= nckpt_allocs[0];
            g_ckpt_allocs_q[1] <= nckpt_allocs[1];
          end
        end
      end

      // ---- Part A Formal Assertions ----
      always_comb begin
        if (past_valid_q && !rst) begin
          // A1: Swap NEVER allocates a new physical tag or emits an old tag
          if (eff_swap_c[0]) begin
            assert (!rn_anv[0]);
            assert (!rn_aov[0]);
          end
          if (eff_swap_c[1]) begin
            assert (!rn_anv[1]);
            assert (!rn_aov[1]);
          end

          // A2 & A4 & A5 & A6: Speculative & committed x2/e6 ALWAYS match golden
          assert (dut_spec_x2_c == g_spec_x2_q);
          assert (dut_spec_e6_c == g_spec_e6_q);
          assert (dut_cmt_x2_c  == g_cmt_x2_q);
          assert (dut_cmt_e6_c  == g_cmt_e6_q);

          // A3: Intra-bundle RAW forwarding across a lane-0 swap into lane 1
          if (eff_req_c[0] && eff_req_c[1] && rn_aacc[0] && rn_aacc[1] &&
              eff_swap_c[0] && !do_flush_c && !do_rec_c) begin
            assert (rn_rst[3] == g_spec_e6_q); // lane 1 rs0 (x2) sees pre-swap e6!
            assert (rn_rst[4] == g_spec_x2_q); // lane 1 rs1 (e6) sees pre-swap x2!
          end

          // A7: Global tag conservation, disjointness, non-zero, never-free
          assert (dut_spec_x2_c != '0);
          assert (dut_spec_e6_c != '0);
          assert (dut_spec_x2_c != dut_spec_e6_c);
          assert (dut_cmt_x2_c  != '0);
          assert (dut_cmt_e6_c  != '0);
          assert (dut_cmt_x2_c  != dut_cmt_e6_c);
          assert (!rn_dfree[dut_spec_x2_c]);
          assert (!rn_dfree[dut_spec_e6_c]);
          assert (!rn_dfree[dut_cmt_x2_c]);
          assert (!rn_dfree[dut_cmt_e6_c]);

          // Exact freelist conservation (0 leaked tags!) whenever S1->S2 and C1->C2 are quiescent
          if (!REN_PIPE || (!p1_s1_v_q && (p1_cmt_pend_q == 2'd0))) begin
            assert (rn_fcnt == (PRF_TW + 1)'(INIT_FREE - g_spec_allocs_q));
          end
        end
      end

`ifdef FORMAL_COVER
      logic seen_swap_q, seen_rec_after_swap_q, seen_flush_after_swap_q, seen_cmt_swap_q;
      always_ff @(posedge clk) begin
        if (rst) begin
          seen_swap_q             <= 1'b0;
          seen_rec_after_swap_q   <= 1'b0;
          seen_flush_after_swap_q <= 1'b0;
          seen_cmt_swap_q         <= 1'b0;
        end else begin
          if (eff_swap_c[0] && rn_aacc[0]) seen_swap_q <= 1'b1;
          if (do_rec_c && (g_spec_x2_q != g_ckpt_x2_q[ren_br_rec_id_i])) seen_rec_after_swap_q <= 1'b1;
          if (do_flush_c && (g_spec_x2_q != g_cmt_x2_q)) seen_flush_after_swap_q <= 1'b1;
          if (rn_cswap[0]) seen_cmt_swap_q <= 1'b1;
        end
      end
      always_ff @(posedge clk) begin
        if (past_valid_q && !rst) begin
          cover (seen_rec_after_swap_q && (dut_spec_x2_c == g_spec_x2_q));
          cover (seen_flush_after_swap_q && (dut_spec_x2_c == g_cmt_x2_q));
          cover (seen_cmt_swap_q && (dut_cmt_x2_c == PRF_TW'(38)) && (dut_cmt_e6_c == PRF_TW'(2)));
          // Intra-bundle write x2 in lane 0 + swap in lane 1 -> e6 receives new tag!
          cover (eff_req_c[0] && eff_req_c[1] && !eff_swap_c[0] && (eff_rd0_c == 6'd2) && eff_swap_c[1] && rn_aacc[0] && rn_aacc[1]);
        end
      end
`endif
    end
  endgenerate

  // =========================================================================
  // Part B: LIVE `mosaic_load_queue` Per-Uop `uop.ztso` + 66b I08 OOB Proof
  // =========================================================================
  generate
    if (EN_LQ) begin : g_lq
      localparam int unsigned LQ_E  = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES;
      localparam int unsigned SQ_E  = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES;
      localparam int unsigned TAG_W = mosaic_uop_pkg::TAG_W;
      localparam int unsigned CNT_W = $clog2(LQ_E + 1);
      localparam int unsigned SQ_CNT_W = $clog2(SQ_E + 1);
      localparam int unsigned ID_W  = $bits(mosaic_uop_pkg::uop_id_t);
      localparam int unsigned SQ_ENTRY_W = 2 + 64 + 3 + 64 + 64 + ID_W;
      localparam int unsigned LQ_ENTRY_W = 4 + 64 + 64 + ID_W;

      logic [2:0] next_rob_q;
      logic [3:0] next_gen_q;

      mosaic_uop_pkg::uop_id_t a0_id_c, a1_id_c;
      always_comb begin
        a0_id_c = '0;
        a0_id_c.rob_index = next_rob_q;
        a0_id_c.rob_gen   = next_gen_q;
        a0_id_c.uop_index = 2'd0;
        a1_id_c = '0;
        a1_id_c.rob_index = next_rob_q + 3'd1;
        a1_id_c.rob_gen   = next_gen_q;
        a1_id_c.uop_index = 2'd0;
      end

      // VA != PA translation check (P1-6): virtual base is in 0x8001_0xx0 while translated
      // physical address is in 0x8000_0xx0 (strictly VA[63:6] != PA[63:6]). External snoop
      // may target EITHER PA space (bit[12]==0) OR VA space (bit[12]==1) so formal proves
      // exact PA matching (100% catch on PA, 0 false positives on VA)!
      logic [63:0] a0_base_c, a1_base_c, snoop_pa_c;
      logic [63:0] iss0_pa_c, iss1_pa_c;
      assign a0_base_c  = {55'h0000_0000_8001_00, lq_alloc0_base_i[8:6], 6'd0};
      assign a1_base_c  = {55'h0000_0000_8001_00, lq_alloc1_base_i[8:6], 6'd0};
      assign snoop_pa_c = lq_snoop_pa_i[12]
                        ? {55'h0000_0000_8001_00, lq_snoop_pa_i[8:6], 6'd0}
                        : {55'h0000_0000_8000_00, lq_snoop_pa_i[8:6], 6'd0};

      logic lq_a0_rdy, lq_a1_rdy;
      logic lq_req0_v, lq_req1_v;
      mosaic_uop_pkg::lsu_req_t lq_req0, lq_req1;
      assign iss0_pa_c  = {55'h0000_0000_8000_00, lq_req0.base[8:6], 6'd0};
      assign iss1_pa_c  = {55'h0000_0000_8000_00, lq_req1.base[8:6], 6'd0};
      logic lq_rsp0_rdy, lq_rsp1_rdy;
      mosaic_uop_pkg::lsu_rsp_t lq_rsp0_c, lq_rsp1_c;
      logic lq_res0_v, lq_res1_v;
      mosaic_uop_pkg::uop_id_t lq_res0_id, lq_res1_id;
      logic [TAG_W-1:0]  lq_res0_tag, lq_res1_tag;
      logic [PRF_TW-1:0] lq_res0_gen, lq_res1_gen;
      logic              lq_res0_x0, lq_res1_x0;
      logic [63:0]       lq_res0_data, lq_res0_cause, lq_res0_tval;
      logic [63:0]       lq_res1_data, lq_res1_cause, lq_res1_tval;
      logic              lq_res0_fault, lq_res1_fault;
      logic [7:0]        lq_res0_fmask, lq_res1_fmask;
      logic              lq_viol_v;
      mosaic_uop_pkg::uop_id_t lq_viol_id;
      logic [CNT_W-1:0]  lq_cnt, lq_inf_cnt;
      logic [LQ_E-1:0]   lq_occ;
      logic [31:0]       c0, c1, c2, c3, c4, c5, c6, c7, c8, c9;
      logic [63:0]       lfc, lft, sq_qa;
      logic [2:0]        sq_qs;
      logic [LQ_E*LQ_ENTRY_W-1:0] lq_epay;
      logic              lq_req0_ztso, lq_req1_ztso;
      logic              lq_ztso_viol_v;
      mosaic_uop_pkg::uop_id_t lq_ztso_viol_id;

      // Track every live rob_index in LQ: valid, ztso, oob, line[8:6], issued/completed, replayed
      logic [7:0]  trk_live_q, trk_ztso_q, trk_oob_q, trk_issued_q, trk_done_q, trk_repl_q;
      logic [7:0]  in_lq_rob_c;
      logic [2:0]  trk_line_q [0:7];

      // Only allocate rob indices not already live in LQ (standard ROB uniqueness)
      logic a0_fire_c, a1_fire_c;
      assign a0_fire_c = lq_alloc0_valid_i && !trk_live_q[a0_id_c.rob_index] && lq_a0_rdy;
      assign a1_fire_c = a0_fire_c && lq_alloc1_valid_i && !trk_live_q[a1_id_c.rob_index] && lq_a1_rdy;

      // Track 1 inflight req per port so responses match genuine issued IDs
      logic                    inf0_v_q, inf1_v_q;
      mosaic_uop_pkg::uop_id_t inf0_id_q, inf1_id_q;
      always_comb begin
        lq_rsp0_c       = '0;
        lq_rsp0_c.id    = inf0_id_q;
        lq_rsp0_c.data  = 64'hCAFE_BABE_0000_0001;
        lq_rsp1_c       = '0;
        lq_rsp1_c.id    = inf1_id_q;
        lq_rsp1_c.data  = 64'hCAFE_BABE_0000_0002;
      end
      logic rsp0_fire_c, rsp1_fire_c;
      assign rsp0_fire_c = inf0_v_q && lq_rsp0_valid_i;
      assign rsp1_fire_c = inf1_v_q && lq_rsp1_valid_i;

      logic req0_rdy_eff_c, req1_rdy_eff_c;
      assign req0_rdy_eff_c = lq_req0_ready_i && !inf0_v_q;
      assign req1_rdy_eff_c = lq_req1_ready_i && !inf1_v_q;

      mosaic_load_queue u_lq (
          .clk                    (clk),
          .rst                    (rst),
          .alloc_valid_i          (lq_alloc0_valid_i && !trk_live_q[a0_id_c.rob_index]),
          .alloc_ready_o          (lq_a0_rdy),
          .alloc_id_i             (a0_id_c),
          .alloc_base_i           (a0_base_c),
          .alloc_imm_i            (64'd0),
          .alloc_size_i           (3'd3),
          .alloc_signed_i         (1'b0),
          .alloc_dst_tag_i        (TAG_W'(1)),
          .alloc_dst_gen_i        (PRF_TW'(1)),
          .alloc_dst_x0_i         (1'b0),
          .atomic_id_i            ('0),
          .atomic_valid_i         (1'b0),
          .flush_valid_i          (1'b0),
          .spec_en_i              (1'b1),
          .sq_entry_pay_i         ({(SQ_E*SQ_ENTRY_W){1'b0}}),
          .sq_count_i             ({SQ_CNT_W{1'b0}}),
          .sq_inflight_i          (1'b0),
          .sq_query_addr_o        (sq_qa),
          .sq_query_size_o        (sq_qs),
          .sq_query_valid_i       (1'b0),
          .sq_query_data_i        (64'd0),
          .sq_query_blocked_i     (1'b0),
          .req_valid_o            (lq_req0_v),
          .req_ready_i            (req0_rdy_eff_c),
          .req_o                  (lq_req0),
          .rsp_valid_i            (rsp0_fire_c),
          .rsp_ready_o            (lq_rsp0_rdy),
          .rsp_i                  (lq_rsp0_c),
          .result_valid_o         (lq_res0_v),
          .result_ready_i         (lq_res0_ready_i),
          .result_id_o            (lq_res0_id),
          .result_dst_tag_o       (lq_res0_tag),
          .result_dst_gen_o       (lq_res0_gen),
          .result_dst_x0_o        (lq_res0_x0),
          .result_data_o          (lq_res0_data),
          .result_cause_o         (lq_res0_cause),
          .result_tval_o          (lq_res0_tval),
          .result_fault_o         (lq_res0_fault),
          .result_fwd_mask_o      (lq_res0_fmask),
          .violation_valid_o      (lq_viol_v),
          .violation_id_o         (lq_viol_id),
          .o_count                (lq_cnt),
          .o_inflight_count       (lq_inf_cnt),
          .o_occ                  (lq_occ),
          .o_alloc_ctr            (c0),
          .o_issue_ctr            (c1),
          .o_rsp_ctr              (c2),
          .o_done_ctr             (c3),
          .o_blocked_ctr          (c4),
          .o_fwd_byte_ctr         (c5),
          .o_mem_byte_ctr         (c6),
          .o_fault_ctr            (c7),
          .o_query_mismatch_ctr   (c8),
          .o_replay_ctr           (c9),
          .o_last_fault_cause     (lfc),
          .o_last_fault_tval      (lft),
          .o_entry_pay            (lq_epay),
          .dual_lq_en_i           (1'b1),
          .alloc2_valid_i         (a0_fire_c && lq_alloc1_valid_i && !trk_live_q[a1_id_c.rob_index]),
          .alloc2_ready_o         (lq_a1_rdy),
          .alloc2_id_i            (a1_id_c),
          .alloc2_base_i          (a1_base_c),
          .alloc2_imm_i           (64'd0),
          .alloc2_size_i          (3'd3),
          .alloc2_signed_i        (1'b0),
          .alloc2_dst_tag_i       (TAG_W'(2)),
          .alloc2_dst_gen_i       (PRF_TW'(1)),
          .alloc2_dst_x0_i        (1'b0),
          .req2_valid_o           (lq_req1_v),
          .req2_ready_i           (req1_rdy_eff_c),
          .req2_o                 (lq_req1),
          .rsp2_valid_i           (rsp1_fire_c),
          .rsp2_ready_o           (lq_rsp1_rdy),
          .rsp2_i                 (lq_rsp1_c),
          .result2_valid_o        (lq_res1_v),
          .result2_ready_i        (lq_res1_ready_i),
          .result2_id_o           (lq_res1_id),
          .result2_dst_tag_o      (lq_res1_tag),
          .result2_dst_gen_o      (lq_res1_gen),
          .result2_dst_x0_o       (lq_res1_x0),
          .result2_data_o         (lq_res1_data),
          .result2_cause_o        (lq_res1_cause),
          .result2_tval_o         (lq_res1_tval),
          .result2_fault_o        (lq_res1_fault),
          .result2_fwd_mask_o     (lq_res1_fmask),
          .ooo_wb_en_i            (1'b1),
          .issue0_pa_valid_i      (1'b1),
          .issue0_pa_i            (iss0_pa_c),
          .issue1_pa_valid_i      (1'b1),
          .issue1_pa_i            (iss1_pa_c),
          .alloc_ztso_i           (lq_alloc0_ztso_i),
          .alloc2_ztso_i          (lq_alloc1_ztso_i),
          .alloc_oob_fault_i      (lq_alloc0_oob_i),
          .alloc2_oob_fault_i     (lq_alloc1_oob_i),
          .ztso_ext_snoop_valid_i (lq_snoop_valid_i),
          .ztso_ext_snoop_all_i   (lq_snoop_all_i),
          .ztso_ext_snoop_pa_i    (snoop_pa_c),
          .req_ztso_o             (lq_req0_ztso),
          .req2_ztso_o            (lq_req1_ztso),
          .ztso_snoop_viol_valid_o(lq_ztso_viol_v),
          .ztso_snoop_viol_id_o   (lq_ztso_viol_id)
      );

      always_ff @(posedge clk) begin
        if (rst) begin
          next_rob_q   <= 3'd0;
          next_gen_q   <= 4'd1;
          trk_live_q   <= 8'd0;
          trk_ztso_q   <= 8'd0;
          trk_oob_q    <= 8'd0;
          trk_issued_q <= 8'd0;
          trk_done_q   <= 8'd0;
          trk_repl_q   <= 8'd0;
          inf0_v_q     <= 1'b0;
          inf1_v_q     <= 1'b0;
          inf0_id_q    <= '0;
          inf1_id_q    <= '0;
          for (int i = 0; i < 8; i++) begin
            trk_line_q[i] <= 3'd0;
          end
        end else begin
          // Retire completed results ONLY when no longer resident in LQ (i.e. not replaying)
          if (lq_res0_v && lq_res0_ready_i && !in_lq_rob_c[lq_res0_id.rob_index]) begin
            trk_live_q[lq_res0_id.rob_index]   <= 1'b0;
            trk_issued_q[lq_res0_id.rob_index] <= 1'b0;
            trk_done_q[lq_res0_id.rob_index]   <= 1'b0;
            trk_repl_q[lq_res0_id.rob_index]   <= 1'b0;
          end
          if (lq_res1_v && lq_res1_ready_i && !in_lq_rob_c[lq_res1_id.rob_index]) begin
            trk_live_q[lq_res1_id.rob_index]   <= 1'b0;
            trk_issued_q[lq_res1_id.rob_index] <= 1'b0;
            trk_done_q[lq_res1_id.rob_index]   <= 1'b0;
            trk_repl_q[lq_res1_id.rob_index]   <= 1'b0;
          end
          // Record snoop-triggered replay on any live issued/done uop_ztso load
          if (lq_ztso_viol_v) begin
            for (int i = 0; i < 8; i++) begin
              if (trk_live_q[i] && trk_ztso_q[i] && (trk_issued_q[i] || trk_done_q[i])) begin
                // Conservative: any issued/done TSO load >= violator becomes replay-pending
                if ((3'(i) == lq_ztso_viol_id.rob_index) ||
                    (3'(i - lq_ztso_viol_id.rob_index) < 3'd4)) begin
                  trk_repl_q[i] <= 1'b1;
                end
              end
            end
          end
          // Responses
          if (rsp0_fire_c && lq_rsp0_rdy) begin
            inf0_v_q <= 1'b0;
            trk_done_q[inf0_id_q.rob_index] <= 1'b1;
          end
          if (rsp1_fire_c && lq_rsp1_rdy) begin
            inf1_v_q <= 1'b0;
            trk_done_q[inf1_id_q.rob_index] <= 1'b1;
          end
          // Issues (including re-issue after replay clears trk_repl_q)
          if (lq_req0_v && req0_rdy_eff_c) begin
            inf0_v_q  <= 1'b1;
            inf0_id_q <= lq_req0.id;
            trk_issued_q[lq_req0.id.rob_index] <= 1'b1;
            trk_repl_q[lq_req0.id.rob_index]   <= 1'b0;
          end
          if (lq_req1_v && req1_rdy_eff_c) begin
            inf1_v_q  <= 1'b1;
            inf1_id_q <= lq_req1.id;
            trk_issued_q[lq_req1.id.rob_index] <= 1'b1;
            trk_repl_q[lq_req1.id.rob_index]   <= 1'b0;
          end
          // Allocations
          if (a0_fire_c) begin
            trk_live_q[a0_id_c.rob_index]   <= 1'b1;
            trk_ztso_q[a0_id_c.rob_index]   <= lq_alloc0_ztso_i;
            trk_oob_q[a0_id_c.rob_index]    <= lq_alloc0_oob_i;
            trk_issued_q[a0_id_c.rob_index] <= 1'b0;
            trk_done_q[a0_id_c.rob_index]   <= 1'b0;
            trk_repl_q[a0_id_c.rob_index]   <= 1'b0;
            trk_line_q[a0_id_c.rob_index]   <= a0_base_c[8:6];
            if (a1_fire_c) begin
              trk_live_q[a1_id_c.rob_index]   <= 1'b1;
              trk_ztso_q[a1_id_c.rob_index]   <= lq_alloc1_ztso_i;
              trk_oob_q[a1_id_c.rob_index]    <= lq_alloc1_oob_i;
              trk_issued_q[a1_id_c.rob_index] <= 1'b0;
              trk_done_q[a1_id_c.rob_index]   <= 1'b0;
              trk_repl_q[a1_id_c.rob_index]   <= 1'b0;
              trk_line_q[a1_id_c.rob_index]   <= a1_base_c[8:6];
              next_rob_q <= next_rob_q + 3'd2;
            end else begin
              next_rob_q <= next_rob_q + 3'd1;
            end
          end
        end
      end

      // Compute expected TSO snoop match over live entries currently resident in LQ (`lq_occ` & `lq_epay`)
      logic exp_ztso_hit_c, any_rvwmo_hit_c;
      always_comb begin
        in_lq_rob_c     = 8'd0;
        exp_ztso_hit_c  = 1'b0;
        any_rvwmo_hit_c = 1'b0;
        for (int unsigned p = 0; p < LQ_E; p++) begin
          if (lq_occ[p]) begin
            mosaic_uop_pkg::uop_id_t pid_v;
            pid_v = lq_epay[p*LQ_ENTRY_W + (4 + 64 + 64) +: ID_W];
            in_lq_rob_c[pid_v.rob_index] = 1'b1;
          end
        end
        if (lq_snoop_valid_i) begin
          for (int i = 0; i < 8; i++) begin
            if (in_lq_rob_c[i] && trk_live_q[i] && !trk_oob_q[i] && !trk_repl_q[i] &&
                (trk_issued_q[i] || trk_done_q[i]) &&
                (lq_snoop_all_i || (!lq_snoop_pa_i[12] && (trk_line_q[i] == snoop_pa_c[8:6])))) begin
              if (trk_ztso_q[i]) exp_ztso_hit_c  = 1'b1;
              else               any_rvwmo_hit_c = 1'b1;
            end
          end
        end
      end

      // ---- Part B Formal Assertions ----
      always_comb begin
        if (past_valid_q && !rst) begin
          // B1: req_ztso_o / req2_ztso_o match exact allocated uop.ztso bit
          if (lq_req0_v) begin
            assert (trk_live_q[lq_req0.id.rob_index]);
            assert (lq_req0_ztso == trk_ztso_q[lq_req0.id.rob_index]);
            // B4a: OOB-faulted load NEVER issues to memory
            assert (!trk_oob_q[lq_req0.id.rob_index]);
          end
          if (lq_req1_v) begin
            assert (trk_live_q[lq_req1.id.rob_index]);
            assert (lq_req1_ztso == trk_ztso_q[lq_req1.id.rob_index]);
            assert (!trk_oob_q[lq_req1.id.rob_index]);
          end

          // B2 & B3: Exact per-uop uop.ztso snoop soundness & RVWMO lockless isolation
          assert (lq_ztso_viol_v == exp_ztso_hit_c);
          if (lq_ztso_viol_v) begin
            assert (trk_live_q[lq_ztso_viol_id.rob_index]);
            assert (trk_ztso_q[lq_ztso_viol_id.rob_index] == 1'b1);
          end

          // B4b: OOB-faulted loads retire with exact EXC_LOAD_ACCESS (5) & VA tval
          if (lq_res0_v && trk_oob_q[lq_res0_id.rob_index]) begin
            assert (lq_res0_fault == 1'b1);
            assert (lq_res0_cause == 64'd5);
            assert (lq_res0_tval  == {55'h0000_0000_8001_00, trk_line_q[lq_res0_id.rob_index], 6'd0});
          end
          if (lq_res1_v && trk_oob_q[lq_res1_id.rob_index]) begin
            assert (lq_res1_fault == 1'b1);
            assert (lq_res1_cause == 64'd5);
            assert (lq_res1_tval  == {55'h0000_0000_8001_00, trk_line_q[lq_res1_id.rob_index], 6'd0});
          end
        end
      end

`ifdef FORMAL_COVER
      always_ff @(posedge clk) begin
        if (past_valid_q && !rst) begin
          // Cover 1: Snoop catches live uop.ztso==1 load
          cover (lq_ztso_viol_v && trk_ztso_q[lq_ztso_viol_id.rob_index]);
          // Cover 2: Co-resident uop.ztso==0 load hit by snoop with ZERO replay!
          cover (any_rvwmo_hit_c && !exp_ztso_hit_c && !lq_ztso_viol_v && (|(trk_live_q & trk_ztso_q)));
          // Cover 3: 66b I08 OOB load retires cleanly with EXC_LOAD_ACCESS
          cover (lq_res0_v && trk_oob_q[lq_res0_id.rob_index] && lq_res0_fault && (lq_res0_cause == 64'd5));
        end
      end
`endif
    end
  endgenerate
endmodule
`default_nettype wire
