// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_fp80_fpu.sv -- W4 Chimera-Omni v3.1 Phase 3A Formal Harness
//
// Proves:
//   1. FORMAL_FP80_UNNORMAL : Unnormal / pseudo-Inf / pseudo-NaN -> NV + canonical
//                             indefinite QNaN ({16'hFFFF, 64'hC000_0000_0000_0000})
//                             and FXAM Unsupported classification with NV=0.
//   2. FORMAL_FP80_BASIC    : FABS / FCHS bitwise sign exactness (NV=0 even on
//                             unnormals/NaNs) & FCOM/FUCOM {C3,C2,C1,C0} + NV exactness.
//   3. FORMAL_FP80_PC       : FCW.PC dynamic precision mantissa-LSB zeroing invariant
//                             (PC=24 -> [39:0]==0, PC=53 -> [10:0]==0) + exact 64b vs
//                             53b boundary witnesses (kills PC_IGNORE & TRUNC53).
//   4. FORMAL_INT_BORROW    : Reverse-empowerment integer DIV/DIVU/REM/REMU (*W)
//                             div-by-0 & INT_MIN/-1 RISC-V exact semantics + Zkt.
//   5. FORMAL_MDU_4S_PFLUSH : mosaic_md_unit (PIPE_MUL_4S=1) 4-stage II=1 pflush
//                             younger-ROB cancellation soundness + counter conservation.
//   6. FORMAL_MDU_4S_2ENG   : mosaic_md_unit (MOSAIC_MULDIV_UNITS=2, PIPE_MUL_4S=1)
//                             mixed MUL+DIV/REM + pflush + dual-dest MAC arbitration +
//                             WB-winner lock + counter conservation across both engines.
// ============================================================================

`default_nettype none
`resetall

`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module w4_v31_fp80_fpu_formal (
    input  logic        clk,
    input  logic        rst,
    // FPU stimuli
    input  logic        fpu_req_valid,
    input  logic [5:0]  fpu_req_op_raw,
    input  logic [2:0]  fpu_req_rm,
    input  logic        fpu_req_iw,
    input  logic [63:0] fpu_req_a,
    input  logic [15:0] fpu_req_a_hi16,
    input  logic [63:0] fpu_req_b,
    input  logic [15:0] fpu_req_b_hi16,
    input  logic [63:0] fpu_req_c,
    input  logic [15:0] fpu_req_c_hi16,
    input  logic [1:0]  fpu_req_pc,
    input  logic [2:0]  fpu_int_op,
    input  logic        fpu_sel_fxam,
    input  logic [1:0]  fpu_basic_sel,
    input  logic        fpu_div_edge_sel,
    // MDU 4S stimuli
    input  logic        mdu_req_valid,
    input  logic [2:0]  mdu_req_op_raw,
    input  logic        mdu_req_w,
    input  logic [3:0]  mdu_req_a_lo,
    input  logic [3:0]  mdu_req_b_lo,
    input  logic [2:0]  mdu_req_rob,
    input  logic [3:0]  mdu_req_tag1,
    input  logic [3:0]  mdu_req_tag2,
    input  logic        mdu_mac_v,
    input  logic        mdu_mac_dst2_v,
    input  logic        mdu_wb_ready,
    input  logic        mdu_wb2_ready,
    input  logic        mdu_flush,
    input  logic        mdu_pflush_v,
    input  logic [2:0]  mdu_pflush_head,
    input  logic [3:0]  mdu_pflush_keep
);

  logic f_past_valid;
  initial f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  // Clean synchronous reset on cycle 0, deasserted thereafter
  always_comb begin
    if (!f_past_valid) assume (rst);
    else               assume (!rst);
  end

`ifdef FORMAL_MDU_4S_PFLUSH
  // ==========================================================================
  // Proof 5: mosaic_md_unit (PIPE_MUL_4S=1) 4-Stage pflush Soundness
  // ==========================================================================
  localparam int unsigned ROB_N = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES; // 8 in SBY
  localparam int unsigned IDX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX; // 3
  localparam int unsigned OCC_W = $clog2(ROB_N + 1); // 4
  localparam int unsigned TAG_W = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG; // 4

  mosaic_pkg::md_op_e mdu_op_c;
  always_comb begin
    case (mdu_req_op_raw[1:0])
      2'd0:    mdu_op_c = mosaic_pkg::MD_MUL;
      2'd1:    mdu_op_c = mosaic_pkg::MD_MULH;
      2'd2:    mdu_op_c = mosaic_pkg::MD_MULHSU;
      default: mdu_op_c = mosaic_pkg::MD_MULHU;
    endcase
  end

  always_comb begin
    assume (mdu_pflush_keep <= OCC_W'(ROB_N));
  end

  logic                      mdu_req_ready;
  mosaic_uop_pkg::wb_event_t mdu_wb_ev, mdu_wb2_ev;
  logic                      mdu_wb_valid, mdu_wb2_valid, mdu_busy;
  logic [31:0]               mdu_acc_ctr, mdu_cmp_ctr, mdu_can_ctr, mdu_kill_ctr;

  mosaic_md_unit #(
      .HART_ID(0),
      .PIPE_MUL_4S(1'b1)
  ) u_mdu (
      .clk(clk), .rst(rst),
      .req_valid(mdu_req_valid), .req_ready(mdu_req_ready),
      .req_op(mdu_op_c), .req_w(mdu_req_w),
      .req_a({60'd0, mdu_req_a_lo}), .req_b({60'd0, mdu_req_b_lo}),
      .req_rob_index(mdu_req_rob), .req_rob_gen(4'd1), .req_uop_index(2'd0),
      .req_dst_tag(mdu_req_tag1), .req_dst_gen(4'd1),
      .flush_i(mdu_flush),
      .wb_ev(mdu_wb_ev), .wb_valid(mdu_wb_valid), .wb_ready(mdu_wb_ready),
      .o_busy(mdu_busy),
      .o_accepted_ctr(mdu_acc_ctr), .o_completed_ctr(mdu_cmp_ctr),
      .o_cancelled_ctr(mdu_can_ctr), .o_killed_res_ctr(mdu_kill_ctr),
      .fast_mul_en_i(1'b1),
      .pflush_valid_i(mdu_pflush_v),
      .pflush_head_i(mdu_pflush_head),
      .pflush_keep_i(mdu_pflush_keep),
      .req_mac_valid_i(mdu_mac_v),
      .req_mac_addw_i(1'b0),
      .req_mac_dst2_v_i(mdu_mac_v && mdu_mac_dst2_v),
      .req_mac_c_i(64'd0),
      .req_dst2_tag_i(mdu_req_tag2),
      .req_dst2_gen_i(4'd2),
      .wb2_valid_o(mdu_wb2_valid),
      .wb2_ev_o(mdu_wb2_ev),
      .wb2_ready_i(mdu_wb2_ready)
  );

  // Independent canonical modular-distance circular ROB age specification
  function automatic logic spec_younger(input logic [IDX_W-1:0] idx);
    logic [OCC_W-1:0] dist_v;
    if (idx >= mdu_pflush_head) dist_v = OCC_W'(idx) - OCC_W'(mdu_pflush_head);
    else                        dist_v = (OCC_W'(ROB_N) - OCC_W'(mdu_pflush_head)) + OCC_W'(idx);
    spec_younger = mdu_pflush_v && (dist_v >= mdu_pflush_keep);
  endfunction

  // Shadow 4-stage pipeline tracking (slots 0=M1a, 1=M1b, 2=M2, 3=M3)
  logic [3:0]       sh_v;
  logic [IDX_W-1:0] sh_rob  [4];
  logic [TAG_W-1:0] sh_tag1 [4];
  logic [TAG_W-1:0] sh_tag2 [4];
  logic [3:0]       sh_dual;
  logic             sh_sent1, sh_sent2;

  logic [3:0] sh_kill;
  logic       sh_out_live, sh_wb1_v, sh_wb2_v, sh_wb1_fire, sh_wb2_fire;
  logic       sh_done1, sh_done2, sh_res_done, sh_adv, sh_acc;
  logic [31:0] sh_occ;

  always_comb begin
    for (int k = 0; k < 4; k++) begin
      sh_kill[k] = sh_v[k] && spec_younger(sh_rob[k]);
    end
    sh_out_live = sh_v[3] && !sh_kill[3] && !rst && !mdu_flush;
    sh_wb1_v    = sh_out_live && !sh_sent1;
    sh_wb2_v    = sh_out_live && sh_dual[3] && !sh_sent2;
    sh_wb1_fire = sh_wb1_v && mdu_wb_ready;
    sh_wb2_fire = sh_wb2_v && mdu_wb2_ready;
    sh_done1    = sh_sent1 || sh_wb1_fire;
    sh_done2    = !sh_dual[3] || sh_sent2 || sh_wb2_fire;
    sh_res_done = sh_out_live && sh_done1 && sh_done2;
    sh_adv      = !sh_v[3] || sh_kill[3] || sh_res_done;
    sh_acc      = mdu_req_valid && !rst && !mdu_flush && !mdu_pflush_v && sh_adv;
    sh_occ      = {31'd0, sh_v[0]} + {31'd0, sh_v[1]} + {31'd0, sh_v[2]} + {31'd0, sh_v[3]};
  end

  always_ff @(posedge clk) begin
    if (rst || mdu_flush) begin
      sh_v     <= 4'b0000;
      sh_sent1 <= 1'b0;
      sh_sent2 <= 1'b0;
    end else begin
      if (sh_adv) begin
        sh_v[3]    <= sh_v[2] && !sh_kill[2];
        sh_v[2]    <= sh_v[1] && !sh_kill[1];
        sh_v[1]    <= sh_v[0] && !sh_kill[0];
        sh_v[0]    <= sh_acc;
        sh_rob[3]  <= sh_rob[2];  sh_tag1[3] <= sh_tag1[2]; sh_tag2[3] <= sh_tag2[2]; sh_dual[3] <= sh_dual[2];
        sh_rob[2]  <= sh_rob[1];  sh_tag1[2] <= sh_tag1[1]; sh_tag2[2] <= sh_tag2[1]; sh_dual[2] <= sh_dual[1];
        sh_rob[1]  <= sh_rob[0];  sh_tag1[1] <= sh_tag1[0]; sh_tag2[1] <= sh_tag2[0]; sh_dual[1] <= sh_dual[0];
        sh_rob[0]  <= mdu_req_rob;
        sh_tag1[0] <= mdu_req_tag1;
        sh_tag2[0] <= mdu_req_tag2;
        sh_dual[0] <= mdu_mac_v && mdu_mac_dst2_v;
        sh_sent1   <= 1'b0;
        sh_sent2   <= 1'b0;
      end else begin
        sh_v[3] <= 1'b1;
        sh_v[2] <= sh_v[2] && !sh_kill[2];
        sh_v[1] <= sh_v[1] && !sh_kill[1];
        sh_v[0] <= sh_v[0] && !sh_kill[0];
        if (sh_wb1_fire) sh_sent1 <= 1'b1;
        if (sh_wb2_fire) sh_sent2 <= 1'b1;
      end
    end
  end

  always_comb begin
    if (f_past_valid && !rst) begin
      // Exact valid & ready equivalence across all 4 stages under arbitrary pflush
      assert (mdu_req_ready == (!mdu_flush && !mdu_pflush_v && sh_adv));
      assert (mdu_wb_valid  == sh_wb1_v);
      assert (mdu_wb2_valid == sh_wb2_v);
      // No squashed younger ROB entry may ever appear on WB1 or WB2
      if (mdu_wb_valid) begin
        assert (!spec_younger(mdu_wb_ev.id.rob_index));
        assert (mdu_wb_ev.id.rob_index == sh_rob[3]);
        assert (mdu_wb_ev.dst.tag      == sh_tag1[3]);
      end
      if (mdu_wb2_valid) begin
        assert (!spec_younger(mdu_wb2_ev.id.rob_index));
        assert (mdu_wb2_ev.id.rob_index == sh_rob[3]);
        assert (mdu_wb2_ev.dst.tag      == sh_tag2[3]);
      end
      // Exact counter conservation across arbitrary flushes & pflush cancellations
      assert (mdu_acc_ctr == (mdu_cmp_ctr + mdu_can_ctr + sh_occ));
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk) begin
    if (f_past_valid && !rst) begin
      // Witness: all 4 stages occupied simultaneously, pflush kills younger 2 and keeps older 2
      cover (sh_v == 4'b1111 && mdu_pflush_v && (sh_kill == 4'b0011));
      // Witness: dual-dest MAC retires cleanly after a pflush killed a younger slot
      cover (mdu_wb_valid && mdu_wb2_valid && (mdu_can_ctr >= 32'd2) && (mdu_cmp_ctr >= 32'd1));
    end
  end
`endif

`elsif FORMAL_MDU_4S_2ENG
  // ==========================================================================
  // Proof 6: mosaic_md_unit (MOSAIC_MULDIV_UNITS=2, PIPE_MUL_4S=1) Mixed
  // MUL + DIV/REM + pflush + Dual-Dest MAC Arbitration & WB-Winner Lock
  // ==========================================================================
  localparam int unsigned ROB_N = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES; // 8 in SBY
  localparam int unsigned IDX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX; // 3
  localparam int unsigned OCC_W = $clog2(ROB_N + 1); // 4
  localparam int unsigned TAG_W = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG; // 4

  mosaic_pkg::md_op_e mdu_op_c;
  always_comb begin
    case (mdu_req_op_raw)
      3'd0:    mdu_op_c = mosaic_pkg::MD_MUL;
      3'd1:    mdu_op_c = mosaic_pkg::MD_MULH;
      3'd2:    mdu_op_c = mosaic_pkg::MD_MULHSU;
      3'd3:    mdu_op_c = mosaic_pkg::MD_MULHU;
      3'd4:    mdu_op_c = mosaic_pkg::MD_DIV;
      3'd5:    mdu_op_c = mosaic_pkg::MD_DIVU;
      3'd6:    mdu_op_c = mosaic_pkg::MD_REM;
      default: mdu_op_c = mosaic_pkg::MD_REMU;
    endcase
  end

  logic                      mdu_req_ready;
  mosaic_uop_pkg::wb_event_t mdu_wb_ev, mdu_wb2_ev;
  logic                      mdu_wb_valid, mdu_wb2_valid, mdu_busy;
  logic [31:0]               mdu_acc_ctr, mdu_cmp_ctr, mdu_can_ctr, mdu_kill_ctr;

  mosaic_md_unit #(
      .HART_ID(0),
      .PIPE_MUL_4S(1'b1)
  ) u_mdu (
      .clk(clk), .rst(rst),
      .req_valid(mdu_req_valid), .req_ready(mdu_req_ready),
      .req_op(mdu_op_c), .req_w(mdu_req_w),
      .req_a({60'd0, mdu_req_a_lo}), .req_b({60'd0, mdu_req_b_lo}),
      .req_rob_index(mdu_req_rob), .req_rob_gen(4'd1), .req_uop_index(2'd0),
      .req_dst_tag(mdu_req_tag1), .req_dst_gen(4'd1),
      .flush_i(mdu_flush),
      .wb_ev(mdu_wb_ev), .wb_valid(mdu_wb_valid), .wb_ready(mdu_wb_ready),
      .o_busy(mdu_busy),
      .o_accepted_ctr(mdu_acc_ctr), .o_completed_ctr(mdu_cmp_ctr),
      .o_cancelled_ctr(mdu_can_ctr), .o_killed_res_ctr(mdu_kill_ctr),
      .fast_mul_en_i(1'b1),
      .pflush_valid_i(mdu_pflush_v),
      .pflush_head_i(mdu_pflush_head),
      .pflush_keep_i(mdu_pflush_keep),
      .req_mac_valid_i(mdu_mac_v),
      .req_mac_addw_i(1'b0),
      .req_mac_dst2_v_i(mdu_mac_v && mdu_mac_dst2_v),
      .req_mac_c_i(64'd0),
      .req_dst2_tag_i(mdu_req_tag2),
      .req_dst2_gen_i(4'd2),
      .wb2_valid_o(mdu_wb2_valid),
      .wb2_ev_o(mdu_wb2_ev),
      .wb2_ready_i(mdu_wb2_ready)
  );

  // Independent canonical modular-distance circular ROB age specification
  function automatic logic spec_younger(input logic [IDX_W-1:0] idx);
    logic [OCC_W-1:0] dist_v;
    if (idx >= mdu_pflush_head) dist_v = OCC_W'(idx) - OCC_W'(mdu_pflush_head);
    else                        dist_v = (OCC_W'(ROB_N) - OCC_W'(mdu_pflush_head)) + OCC_W'(idx);
    spec_younger = mdu_pflush_v && (dist_v >= mdu_pflush_keep);
  endfunction

  // Structural 2-engine architectural shadow specification (engines 0 & 1):
  //   Each engine holds either 1 iterative DIV/REM op (with exact DIEL countdown)
  //   OR a 4-stage II=1 pipelined MUL/MAC (slots 0=M1a..3=M3), coordinated by
  //   round-robin request/WB dispatch, WB-winner lock, dual-dest MAC split WB,
  //   and independent modular-distance circular ROB pflush cancellation.
  logic [1:0]       sh_iv;
  logic [IDX_W-1:0] sh_irob   [2];
  logic [TAG_W-1:0] sh_itag1  [2];
  logic [6:0]       sh_icnt   [2];
  logic [3:0]       sh_pv     [2];
  logic [IDX_W-1:0] sh_prob   [2][4];
  logic [TAG_W-1:0] sh_ptag1  [2][4];
  logic [TAG_W-1:0] sh_ptag2  [2][4];
  logic [3:0]       sh_pdual  [2];
  logic             sh_req_rr, sh_res_rr, sh_hold_v, sh_hold_e;
  logic             sh_sent1, sh_sent2;
  logic [31:0]      sh_acc_e [2];
  logic [31:0]      sh_cmp_e [2];
  logic [31:0]      sh_can_e [2];

  always_comb begin
    assume (mdu_pflush_keep <= OCC_W'(ROB_N));
  end

  logic [1:0]       sh_idone, sh_ikill, sh_out_v, sh_out_kill, sh_out_live, sh_out_dual;
  logic [3:0]       sh_pkill [2];
  logic [IDX_W-1:0] sh_out_rob  [2];
  logic [TAG_W-1:0] sh_out_tag1 [2];
  logic [TAG_W-1:0] sh_out_tag2 [2];
  logic [1:0]       sh_rdy2, sh_res_rdy_nopf, sh_eng_rdy, sh_eng_res_rdy, sh_eng_acc, sh_eng_adv;
  logic             sh_res_e, sh_res_v, sh_res_nopf_e, sh_res_nopf_v;
  logic             sh_req_e, sh_req_sel_v, sh_req_ready, sh_req_fire;
  logic             sh_is_dual, sh_wb1_v, sh_wb2_v, sh_wb1_fire, sh_wb2_fire;
  logic             sh_done1, sh_done2, sh_res_done, sh_req_is_mul;
  logic [31:0]      sh_occ_e [2];
  logic [31:0]      sh_can_inc_e [2];
  logic [31:0]      sh_occ;

  always_comb begin
    sh_req_is_mul = !mdu_req_op_raw[2];
    for (int e = 0; e < 2; e++) begin
      sh_idone[e]    = sh_iv[e] && (sh_icnt[e] == 7'd0);
      sh_ikill[e]    = sh_iv[e] && spec_younger(sh_irob[e]);
      for (int k = 0; k < 4; k++) begin
        sh_pkill[e][k] = sh_pv[e][k] && spec_younger(sh_prob[e][k]);
      end
      sh_out_kill[e] = sh_iv[e] ? sh_ikill[e] : sh_pkill[e][3];
      sh_out_v[e]    = !rst && !mdu_flush && (sh_idone[e] || sh_pv[e][3]);
      sh_out_live[e] = sh_out_v[e] && !sh_out_kill[e];
      sh_out_dual[e] = !sh_iv[e] && sh_pdual[e][3];
      sh_out_rob[e]  = sh_iv[e] ? sh_irob[e]  : sh_prob[e][3];
      sh_out_tag1[e] = sh_iv[e] ? sh_itag1[e] : sh_ptag1[e][3];
      sh_out_tag2[e] = sh_ptag2[e][3];
      sh_rdy2[e]     = !sh_out_dual[e] || sh_sent2 || mdu_wb2_ready;
      sh_occ_e[e]    = {31'd0, sh_iv[e]} +
                       {31'd0, sh_pv[e][0]} + {31'd0, sh_pv[e][1]} +
                       {31'd0, sh_pv[e][2]} + {31'd0, sh_pv[e][3]};
      sh_can_inc_e[e] = mdu_flush
                        ? sh_occ_e[e]
                        : ({31'd0, sh_ikill[e]} +
                           {31'd0, sh_pkill[e][0]} + {31'd0, sh_pkill[e][1]} +
                           {31'd0, sh_pkill[e][2]} + {31'd0, sh_pkill[e][3]});
    end
    sh_occ = sh_occ_e[0] + sh_occ_e[1];

    // Pflush-free WB winner for PIPE_MUL_4S admission ready
    if (sh_hold_v) begin
      sh_res_nopf_e = sh_hold_e;
      sh_res_nopf_v = sh_out_v[sh_hold_e];
    end else if (sh_out_v[sh_res_rr]) begin
      sh_res_nopf_e = sh_res_rr;
      sh_res_nopf_v = 1'b1;
    end else if (sh_out_v[~sh_res_rr]) begin
      sh_res_nopf_e = ~sh_res_rr;
      sh_res_nopf_v = 1'b1;
    end else begin
      sh_res_nopf_e = 1'b0;
      sh_res_nopf_v = 1'b0;
    end

    // Actual WB winner (excluding pflush-killed outputs)
    if (sh_hold_v) begin
      sh_res_e = sh_hold_e;
      sh_res_v = sh_out_live[sh_hold_e];
    end else if (sh_out_live[sh_res_rr]) begin
      sh_res_e = sh_res_rr;
      sh_res_v = 1'b1;
    end else if (sh_out_live[~sh_res_rr]) begin
      sh_res_e = ~sh_res_rr;
      sh_res_v = 1'b1;
    end else begin
      sh_res_e = 1'b0;
      sh_res_v = 1'b0;
    end

    sh_is_dual  = sh_res_v && sh_out_dual[sh_res_e];
    sh_wb1_v    = sh_res_v && !sh_sent1;
    sh_wb2_v    = sh_is_dual && !sh_sent2;
    sh_wb1_fire = sh_wb1_v && mdu_wb_ready;
    sh_wb2_fire = sh_wb2_v && mdu_wb2_ready;
    sh_done1    = sh_sent1 || sh_wb1_fire;
    sh_done2    = !sh_is_dual || sh_sent2 || sh_wb2_fire;
    sh_res_done = sh_res_v && sh_done1 && sh_done2;

    for (int e = 0; e < 2; e++) begin
      sh_res_rdy_nopf[e] = !rst && !mdu_flush && (sh_res_nopf_e == e[0]) &&
                           (sh_sent1 || mdu_wb_ready) && sh_rdy2[e];
      sh_eng_rdy[e]      = !rst && !mdu_flush && !sh_iv[e] &&
                           (sh_req_is_mul ? (!sh_pv[e][3] || sh_res_rdy_nopf[e])
                                          : (sh_pv[e] == 4'd0));
      sh_eng_res_rdy[e]  = !rst && !mdu_flush && !sh_out_kill[e] && (sh_res_e == e[0]) &&
                           (sh_sent1 || mdu_wb_ready) && sh_rdy2[e];
      sh_eng_adv[e]      = !sh_pv[e][3] || sh_pkill[e][3] || sh_eng_res_rdy[e];
    end

    if (sh_eng_rdy[sh_req_rr]) begin
      sh_req_e     = sh_req_rr;
      sh_req_sel_v = 1'b1;
    end else if (sh_eng_rdy[~sh_req_rr]) begin
      sh_req_e     = ~sh_req_rr;
      sh_req_sel_v = 1'b1;
    end else begin
      sh_req_e     = 1'b0;
      sh_req_sel_v = 1'b0;
    end

    sh_req_ready = sh_req_sel_v && !rst && !mdu_flush && !mdu_pflush_v;
    sh_req_fire  = mdu_req_valid && sh_req_ready;
    for (int e = 0; e < 2; e++) begin
      sh_eng_acc[e] = sh_req_fire && (sh_req_e == e[0]);
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      sh_iv       <= 2'b00;
      sh_pv[0]    <= 4'b0000;
      sh_pv[1]    <= 4'b0000;
      sh_req_rr   <= 1'b0;
      sh_res_rr   <= 1'b0;
      sh_hold_v   <= 1'b0;
      sh_hold_e   <= 1'b0;
      sh_sent1    <= 1'b0;
      sh_sent2    <= 1'b0;
      sh_acc_e[0] <= 32'd0; sh_acc_e[1] <= 32'd0;
      sh_cmp_e[0] <= 32'd0; sh_cmp_e[1] <= 32'd0;
      sh_can_e[0] <= 32'd0; sh_can_e[1] <= 32'd0;
    end else begin
      for (int e = 0; e < 2; e++) begin
        if (sh_eng_acc[e])                                 sh_acc_e[e] <= sh_acc_e[e] + 32'd1;
        if (sh_res_done && (sh_res_e == e[0]))             sh_cmp_e[e] <= sh_cmp_e[e] + 32'd1;
        if (sh_can_inc_e[e] != 32'd0)                      sh_can_e[e] <= sh_can_e[e] + sh_can_inc_e[e];
      end
      if (mdu_flush) begin
        sh_iv     <= 2'b00;
        sh_pv[0]  <= 4'b0000;
        sh_pv[1]  <= 4'b0000;
        sh_req_rr <= 1'b0;
        sh_res_rr <= 1'b0;
        sh_hold_v <= 1'b0;
        sh_hold_e <= 1'b0;
        sh_sent1  <= 1'b0;
        sh_sent2  <= 1'b0;
      end else begin
        if (sh_req_fire) sh_req_rr <= ~sh_req_e;
        if (sh_res_done || (sh_hold_v && sh_out_kill[sh_hold_e])) begin
          if (sh_res_done) sh_res_rr <= ~sh_res_e;
          sh_hold_v <= 1'b0;
          sh_sent1  <= 1'b0;
          sh_sent2  <= 1'b0;
        end else if (sh_res_v) begin
          sh_hold_v <= 1'b1;
          sh_hold_e <= sh_res_e;
          if (sh_wb1_fire) sh_sent1 <= 1'b1;
          if (sh_wb2_fire) sh_sent2 <= 1'b1;
        end

        for (int e = 0; e < 2; e++) begin
          // Iterative DIV/REM tracking
          if (sh_eng_acc[e] && !sh_req_is_mul) begin
            sh_iv[e]    <= 1'b1;
            sh_irob[e]  <= mdu_req_rob;
            sh_itag1[e] <= mdu_req_tag1;
            sh_icnt[e]  <= mdu_req_w ? 7'd32 : 7'd64;
          end else if (sh_ikill[e] || (sh_idone[e] && sh_eng_res_rdy[e])) begin
            sh_iv[e]    <= 1'b0;
            sh_icnt[e]  <= 7'd0;
          end else if (sh_iv[e] && (sh_icnt[e] != 7'd0)) begin
            sh_icnt[e]  <= sh_icnt[e] - 7'd1;
          end

          // 4-stage II=1 pipelined MUL/MAC tracking
          if (sh_eng_adv[e]) begin
            sh_pv[e][3] <= sh_pv[e][2] && !sh_pkill[e][2];
            sh_pv[e][2] <= sh_pv[e][1] && !sh_pkill[e][1];
            sh_pv[e][1] <= sh_pv[e][0] && !sh_pkill[e][0];
            sh_pv[e][0] <= sh_eng_acc[e] && sh_req_is_mul;
            for (int k = 3; k >= 1; k--) begin
              sh_prob[e][k]  <= sh_prob[e][k-1];
              sh_ptag1[e][k] <= sh_ptag1[e][k-1];
              sh_ptag2[e][k] <= sh_ptag2[e][k-1];
              sh_pdual[e][k] <= sh_pdual[e][k-1];
            end
            sh_prob[e][0]  <= mdu_req_rob;
            sh_ptag1[e][0] <= mdu_req_tag1;
            sh_ptag2[e][0] <= mdu_req_tag2;
            sh_pdual[e][0] <= mdu_mac_v && mdu_mac_dst2_v;
          end else begin
            sh_pv[e][3] <= 1'b1;
            sh_pv[e][2] <= sh_pv[e][2] && !sh_pkill[e][2];
            sh_pv[e][1] <= sh_pv[e][1] && !sh_pkill[e][1];
            sh_pv[e][0] <= sh_pv[e][0] && !sh_pkill[e][0];
          end
        end
      end
    end
  end

  always_comb begin
    if (f_past_valid && !rst) begin
      // Exact 2-engine ready, busy, WB1, WB2, and WB-winner lock equivalence
      assert (mdu_req_ready == sh_req_ready);
      assert (mdu_busy      == ((|sh_iv) || (|sh_pv[0]) || (|sh_pv[1])));
      assert (mdu_wb_valid  == sh_wb1_v);
      assert (mdu_wb2_valid == sh_wb2_v);
      // No squashed younger ROB entry & exact PRF identity on WB1/WB2 across engines
      if (mdu_wb_valid) begin
        assert (!spec_younger(mdu_wb_ev.id.rob_index));
        assert (mdu_wb_ev.id.rob_index == sh_out_rob[sh_res_e]);
        assert (mdu_wb_ev.dst.tag      == sh_out_tag1[sh_res_e]);
      end
      if (mdu_wb2_valid) begin
        assert (!spec_younger(mdu_wb2_ev.id.rob_index));
        assert (!sh_iv[sh_res_e]);
        assert (mdu_wb2_ev.id.rob_index == sh_out_rob[sh_res_e]);
        assert (mdu_wb2_ev.dst.tag      == sh_out_tag2[sh_res_e]);
      end
      // Exact per-engine event-counter agreement & conservation across BOTH engines
      assert (mdu_acc_ctr == (sh_acc_e[0] + sh_acc_e[1]));
      assert (mdu_cmp_ctr == (sh_cmp_e[0] + sh_cmp_e[1]));
      assert (mdu_can_ctr == (sh_can_e[0] + sh_can_e[1]));
      assert (sh_acc_e[0] == (sh_cmp_e[0] + sh_can_e[0] + sh_occ_e[0]));
      assert (sh_acc_e[1] == (sh_cmp_e[1] + sh_can_e[1] + sh_occ_e[1]));
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk) begin
    if (f_past_valid && !rst) begin
      // Witness 1: DIV/REM in one engine coexisting with >= 3 pipelined 4S MULs in the other!
      cover ((|sh_iv) && (sh_occ >= 32'd4));
      // Witness 2: Dual-dest MAC retires while a DIV/REM is active in the other engine + pflush cancel!
      cover (mdu_wb_valid && mdu_wb2_valid && (|sh_iv) && (mdu_can_ctr >= 32'd1));
      // Witness 3: Stalled dual-dest MAC locks WB winner across cycles (WB1 fires, WB2 stalls then fires)!
      cover (sh_hold_v && mdu_wb2_valid && !mdu_wb_valid && mdu_wb2_ready);
    end
  end
`endif

`else
  // ==========================================================================
  // Proofs 1..4: mosaic_fpu Native x87 FP80 & Idle Integer Borrow
  // ==========================================================================
  localparam bit FPU_FAST_DIV =
`ifdef FORMAL_INT_BORROW
      1'b1;
`else
      1'b0;
`endif
  localparam bit FPU_PIPE_FMA =
`ifdef FORMAL_FPU_DEEP
      1'b1;
`else
      1'b0;
`endif
  localparam bit FPU_PIPE_DEEP =
`ifdef FORMAL_FPU_DEEP
      1'b1;
`else
      1'b0;
`endif

  logic               dut_req_valid;
  mosaic_pkg::fp_op_e dut_req_op;
  logic [2:0]         dut_req_rm;
  logic               dut_req_iw;
  logic [63:0]        dut_req_a, dut_req_b, dut_req_c;
  logic [15:0]        dut_req_a_hi16, dut_req_b_hi16, dut_req_c_hi16;
  logic               dut_req_fp80_en;
  logic [1:0]         dut_req_fp80_pc;
  logic               dut_req_int_en;
  logic [2:0]         dut_req_int_op;

  logic               dut_req_ready, dut_res_valid;
  logic [63:0]        dut_res_data;
  logic [15:0]        dut_res_hi16;
  logic [3:0]         dut_res_cc;
  logic [4:0]         dut_res_fflags;

  mosaic_fpu #(
      .FAST_DIV_SQRT(FPU_FAST_DIV),
      .PIPE_FMA(FPU_PIPE_FMA),
      .PIPE_FMA_DEEP(FPU_PIPE_DEEP),
      .SLIM_VPU_FP64(1'b0),
      .FP80_EN(1'b1)
  ) u_fpu (
      .clk_i(clk), .rst_i(rst),
      .req_valid_i(dut_req_valid), .req_ready_o(dut_req_ready),
      .req_op_i(dut_req_op), .req_fmt_i(1'b0), .req_rm_i(dut_req_rm),
      .req_iw_i(dut_req_iw), .req_is_i(1'b1),
      .req_a_i(dut_req_a), .req_b_i(dut_req_b), .req_c_i(dut_req_c),
      .req_rob_index_i('0), .req_rob_gen_i('0), .req_uop_index_i('0),
      .flush_i(1'b0),
      .res_valid_o(dut_res_valid), .res_ready_i(1'b1),
      .res_data_o(dut_res_data), .res_fflags_o(dut_res_fflags),
      .res_rob_index_o(), .res_rob_gen_o(), .res_uop_index_o(),
      .o_busy(), .o_latency_o(), .o_iter(),
      .o_accepted_ctr(), .o_completed_ctr(), .o_cancelled_ctr(), .o_killed_res_ctr(),
      .fast_div_en_i(FPU_FAST_DIV),
      .req_fmt_ext_en_i(1'b0), .req_fmt_ext_i(2'd0),
      .pflush_valid_i(1'b0), .pflush_head_i('0), .pflush_keep_i('0),
      .req_fp80_en_i(dut_req_fp80_en),
      .req_a_hi16_i(dut_req_a_hi16), .req_b_hi16_i(dut_req_b_hi16), .req_c_hi16_i(dut_req_c_hi16),
      .req_fp80_pc_i(dut_req_fp80_pc),
      .req_fp80_aux_op_i(2'd0), .req_fp80_to_narrow_i(1'b0),
      .res_data_hi16_o(dut_res_hi16), .res_fp80_cc_o(dut_res_cc),
      .req_int_borrow_en_i(dut_req_int_en), .req_int_borrow_op_i(dut_req_int_op)
  );

  // Common valid rounding mode assumption (0..4)
  always_comb assume (fpu_req_rm <= 3'd4);

  logic issued_q;
  logic [63:0] cap_a_q, cap_b_q;
  logic [15:0] cap_a_hi_q, cap_b_hi_q;
  logic [1:0]  cap_pc_q, cap_basic_q;
  logic        cap_fxam_q, cap_iw_q, cap_edge_q;
  logic [2:0]  cap_int_op_q;
  mosaic_pkg::fp_op_e cap_op_q;

`ifdef FORMAL_FP80_UNNORMAL
  // Proof 1: Unnormal / pseudo-Inf / pseudo-NaN -> NV + canonical indefinite QNaN
  always_comb begin
    assume (fpu_req_a_hi16[14:0] != 15'd0);
    assume (fpu_req_a[63] == 1'b0); // J-bit == 0 -> unnormal/pseudo-Inf/pseudo-NaN
    dut_req_valid   = fpu_req_valid && !issued_q;
    dut_req_fp80_en = 1'b1;
    dut_req_int_en  = 1'b0;
    dut_req_int_op  = 3'd0;
    dut_req_iw      = 1'b0;
    dut_req_rm      = fpu_req_rm;
    dut_req_fp80_pc = fpu_req_pc;
    dut_req_a       = fpu_req_a;
    dut_req_a_hi16  = fpu_req_a_hi16;
`ifdef FORMAL_COVER
    // Constant +1.0 for b/c keeps the 64x64 multiplier out of cover SMT while
    // exercising arbitrary unnormal a on both FADD/FSUB and FXAM.
    dut_req_b       = 64'h8000_0000_0000_0000;
    dut_req_b_hi16  = 16'h3FFF;
    dut_req_c       = 64'd0;
    dut_req_c_hi16  = 16'd0;
`else
    dut_req_b       = fpu_req_b;
    dut_req_b_hi16  = fpu_req_b_hi16;
    dut_req_c       = fpu_req_c;
    dut_req_c_hi16  = fpu_req_c_hi16;
`endif
    if (fpu_sel_fxam) begin
      dut_req_op = mosaic_pkg::FP_CLASS;
    end else begin
`ifdef FORMAL_COVER
      dut_req_op = fpu_req_op_raw[0] ? mosaic_pkg::FP_SUB : mosaic_pkg::FP_ADD;
`else
      case (fpu_req_op_raw[1:0])
        2'd0:    dut_req_op = mosaic_pkg::FP_ADD;
        2'd1:    dut_req_op = mosaic_pkg::FP_SUB;
        2'd2:    dut_req_op = mosaic_pkg::FP_MUL;
        default: dut_req_op = mosaic_pkg::FP_MADD;
      endcase
`endif
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      issued_q   <= 1'b0;
      cap_fxam_q <= 1'b0;
      cap_a_hi_q <= 16'd0;
    end else if (dut_req_valid && dut_req_ready) begin
      issued_q   <= 1'b1;
      cap_fxam_q <= fpu_sel_fxam;
      cap_a_hi_q <= dut_req_a_hi16;
    end
    if (f_past_valid && !rst && dut_res_valid) begin
      if (cap_fxam_q) begin
        assert (dut_res_fflags == 5'd0);
        assert (dut_res_data   == 64'd0);
        assert (dut_res_cc     == {2'b00, cap_a_hi_q[15], 1'b0});
      end else begin
        assert (dut_res_fflags[4] == 1'b1);
        assert (dut_res_hi16      == 16'hFFFF);
        assert (dut_res_data      == 64'hC000_0000_0000_0000);
      end
`ifdef FORMAL_COVER
      cover (!cap_fxam_q && dut_res_fflags[4] && dut_res_hi16 == 16'hFFFF);
      cover ( cap_fxam_q && dut_res_cc == 4'b0010);
`endif
    end
  end

`elsif FORMAL_FP80_BASIC
  // Proof 2: FABS / FCHS / FCOM exactness across ALL 80-bit operands
  always_comb begin
    dut_req_valid   = fpu_req_valid && !issued_q;
    dut_req_fp80_en = 1'b1;
    dut_req_int_en  = 1'b0;
    dut_req_int_op  = 3'd0;
    dut_req_iw      = 1'b0;
    dut_req_rm      = fpu_req_rm;
    dut_req_fp80_pc = 2'b11;
    dut_req_a       = fpu_req_a;
    dut_req_a_hi16  = fpu_req_a_hi16;
    dut_req_c       = 64'd0;
    dut_req_c_hi16  = 16'd0;
    case (fpu_basic_sel)
      2'd0: begin // FABS
        dut_req_op     = mosaic_pkg::FP_SGNJ;
        dut_req_b      = 64'd0;
        dut_req_b_hi16 = 16'h0000;
      end
      2'd1: begin // FCHS
        dut_req_op     = mosaic_pkg::FP_SGNJN;
        dut_req_b      = fpu_req_a;
        dut_req_b_hi16 = fpu_req_a_hi16;
      end
      2'd2: begin // FCOM (signaling LT)
        dut_req_op     = mosaic_pkg::FP_CMP_LT;
        dut_req_b      = fpu_req_b;
        dut_req_b_hi16 = fpu_req_b_hi16;
      end
      default: begin // FUCOM (quiet EQ)
        dut_req_op     = mosaic_pkg::FP_CMP_EQ;
        dut_req_b      = fpu_req_b;
        dut_req_b_hi16 = fpu_req_b_hi16;
      end
    endcase
  end

  // Independent specification helper for x87 FP80 classification & compare
  function automatic logic fp80_is_unnormal_spec(input logic [63:0] lo, input logic [15:0] hi);
    fp80_is_unnormal_spec = (hi[14:0] != 15'd0) && !lo[63];
  endfunction
  function automatic logic fp80_is_nan_spec(input logic [63:0] lo, input logic [15:0] hi);
    fp80_is_nan_spec = fp80_is_unnormal_spec(lo, hi) || ((hi[14:0] == 15'h7FFF) && (lo[62:0] != 63'd0));
  endfunction
  function automatic logic fp80_is_snan_spec(input logic [63:0] lo, input logic [15:0] hi);
    fp80_is_snan_spec = fp80_is_unnormal_spec(lo, hi) || ((hi[14:0] == 15'h7FFF) && !lo[62] && (lo[62:0] != 63'd0));
  endfunction
  function automatic logic fp80_is_zero_spec(input logic [63:0] lo, input logic [15:0] hi);
    fp80_is_zero_spec = (hi[14:0] == 15'd0) && (lo == 64'd0);
  endfunction
  function automatic logic fp80_is_inf_spec(input logic [63:0] lo, input logic [15:0] hi);
    fp80_is_inf_spec = (hi[14:0] == 15'h7FFF) && (lo == 64'h8000_0000_0000_0000);
  endfunction
  // Effective exponent field for finite normal/subnormal/pseudo-denormal ordering:
  // pseudo-denormal (exp=0, J=1) has the exact same numeric value as (exp=1, J=1)!
  function automatic logic [78:0] fp80_mag_key_spec(input logic [63:0] lo, input logic [15:0] hi);
    logic [14:0] e_eff;
    e_eff = ((hi[14:0] == 15'd0) && lo[63]) ? 15'd1 : hi[14:0];
    fp80_mag_key_spec = {e_eff, lo};
  endfunction

  always_ff @(posedge clk) begin
    if (rst) begin
      issued_q    <= 1'b0;
      cap_basic_q <= 2'd0;
      cap_a_q     <= 64'd0;
      cap_a_hi_q  <= 16'd0;
      cap_b_q     <= 64'd0;
      cap_b_hi_q  <= 16'd0;
    end else if (dut_req_valid && dut_req_ready) begin
      issued_q    <= 1'b1;
      cap_basic_q <= fpu_basic_sel;
      cap_a_q     <= dut_req_a;
      cap_a_hi_q  <= dut_req_a_hi16;
      cap_b_q     <= dut_req_b;
      cap_b_hi_q  <= dut_req_b_hi16;
    end
    if (f_past_valid && !rst && dut_res_valid) begin
      if (cap_basic_q == 2'd0) begin
        assert (dut_res_data   == cap_a_q);
        assert (dut_res_hi16   == {1'b0, cap_a_hi_q[14:0]});
        assert (dut_res_fflags == 5'd0);
      end else if (cap_basic_q == 2'd1) begin
        assert (dut_res_data   == cap_a_q);
        assert (dut_res_hi16   == {~cap_a_hi_q[15], cap_a_hi_q[14:0]});
        assert (dut_res_fflags == 5'd0);
      end else begin
        logic a_nan, b_nan, a_snan, b_snan, a_z, b_z, a_inf, b_inf;
        logic s_eq, s_lt, s_nv;
        logic [78:0] ka, kb;
        a_nan  = fp80_is_nan_spec(cap_a_q, cap_a_hi_q);
        b_nan  = fp80_is_nan_spec(cap_b_q, cap_b_hi_q);
        a_snan = fp80_is_snan_spec(cap_a_q, cap_a_hi_q);
        b_snan = fp80_is_snan_spec(cap_b_q, cap_b_hi_q);
        a_z    = fp80_is_zero_spec(cap_a_q, cap_a_hi_q);
        b_z    = fp80_is_zero_spec(cap_b_q, cap_b_hi_q);
        a_inf  = fp80_is_inf_spec(cap_a_q, cap_a_hi_q);
        b_inf  = fp80_is_inf_spec(cap_b_q, cap_b_hi_q);
        ka     = fp80_mag_key_spec(cap_a_q, cap_a_hi_q);
        kb     = fp80_mag_key_spec(cap_b_q, cap_b_hi_q);
        if (a_nan || b_nan) begin
          s_nv = (cap_basic_q == 2'd2) ? 1'b1 : (a_snan || b_snan);
          assert (dut_res_cc     == 4'b1101);
          assert (dut_res_data   == 64'd0);
          assert (dut_res_fflags == {s_nv, 4'b0000});
        end else begin
          if (a_z && b_z) begin
            s_eq = 1'b1;
            s_lt = 1'b0;
          end else if (a_inf || b_inf) begin
            s_eq = a_inf && b_inf && (cap_a_hi_q[15] == cap_b_hi_q[15]);
            s_lt = (a_inf && b_inf) ? (cap_a_hi_q[15] && !cap_b_hi_q[15])
                                    : (a_inf ? cap_a_hi_q[15] : !cap_b_hi_q[15]);
          end else if (cap_a_hi_q[15] != cap_b_hi_q[15]) begin
            s_eq = 1'b0;
            s_lt = cap_a_hi_q[15];
          end else begin
            s_eq = (ka == kb);
            s_lt = cap_a_hi_q[15] ? (ka > kb) : (ka < kb);
          end
          assert (dut_res_fflags == 5'd0);
          assert (dut_res_cc     == (s_eq ? 4'b1000 : (s_lt ? 4'b0001 : 4'b0000)));
          assert (dut_res_data   == {63'd0, (cap_basic_q == 2'd2) ? s_lt : s_eq});
        end
      end
`ifdef FORMAL_COVER
      cover (cap_basic_q == 2'd2 && dut_res_cc == 4'b1000);
      cover (cap_basic_q == 2'd2 && dut_res_cc == 4'b0001);
      cover (cap_basic_q == 2'd2 && dut_res_cc == 4'b1101);
`endif
    end
  end

`elsif FORMAL_FP80_PC
  // Proof 3: FCW.PC mantissa-LSB zeroing invariant + exact 64b/53b precision witness
  always_comb begin
    dut_req_valid   = fpu_req_valid && !issued_q;
    dut_req_op      = fpu_req_op_raw[0] ? mosaic_pkg::FP_SUB : mosaic_pkg::FP_ADD;
    dut_req_fp80_en = 1'b1;
    dut_req_int_en  = 1'b0;
    dut_req_int_op  = 3'd0;
    dut_req_iw      = 1'b0;
    dut_req_rm      = fpu_req_rm;
    dut_req_fp80_pc = fpu_req_pc;
    dut_req_a       = fpu_req_a;
    dut_req_a_hi16  = fpu_req_a_hi16;
    dut_req_b       = fpu_req_b;
    dut_req_b_hi16  = fpu_req_b_hi16;
    dut_req_c       = 64'd0;
    dut_req_c_hi16  = 16'd0;
  end

  logic cap_prec_probe_q;
  always_ff @(posedge clk) begin
    if (rst) begin
      issued_q         <= 1'b0;
      cap_pc_q         <= 2'b11;
      cap_prec_probe_q <= 1'b0;
    end else if (dut_req_valid && dut_req_ready) begin
      issued_q         <= 1'b1;
      cap_pc_q         <= dut_req_fp80_pc;
      cap_prec_probe_q <= (dut_req_op == mosaic_pkg::FP_ADD) &&
                          (dut_req_rm == mosaic_pkg::FP_RM_RNE) &&
                          (dut_req_a_hi16 == 16'h3FFF) && (dut_req_a == 64'h8000_0000_0000_0000) &&
                          (dut_req_b_hi16 == 16'h3FC3) && (dut_req_b == 64'h8000_0000_0000_0000); // 1.0 + 2^-60
    end
    if (f_past_valid && !rst && dut_res_valid) begin
      // Universal mantissa-LSB zeroing invariant across ALL 80-bit inputs & RMs!
      if (cap_pc_q == 2'b00) assert (dut_res_data[39:0] == 40'd0);
      if (cap_pc_q == 2'b10) assert (dut_res_data[10:0] == 11'd0);
      // Exact 64-bit vs 53-bit probe (kills MOSAIC_FPU_MUTANT_FP80_TRUNC53 and PC_IGNORE)
      if (cap_prec_probe_q) begin
        if (cap_pc_q == 2'b11) assert (dut_res_data == 64'h8000_0000_0000_0008);
        if (cap_pc_q == 2'b10) assert (dut_res_data == 64'h8000_0000_0000_0000);
      end
`ifdef FORMAL_COVER
      cover (cap_pc_q == 2'b00 && (dut_res_hi16[14:0] != 15'd0) && (dut_res_hi16[14:0] != 15'h7FFF));
      cover (cap_pc_q == 2'b10 && (dut_res_hi16[14:0] != 15'd0) && (dut_res_hi16[14:0] != 15'h7FFF));
      cover (cap_prec_probe_q && cap_pc_q == 2'b11);
`endif
    end
  end

`elsif FORMAL_INT_BORROW
  // Proof 4: Reverse-Empowerment Integer DIV/DIVU/REM/REMU (*W) Div-by-0 & INT_MIN/-1
  // Launch strictly on cycle 1 (f_past_valid && !rst && !issued_q) to measure exact Zkt latency.
  logic [6:0] cyc_cnt_q;
  always_comb begin
    dut_req_valid   = f_past_valid && !rst && !issued_q;
    dut_req_op      = mosaic_pkg::FP_DIV;
    dut_req_fp80_en = 1'b0;
    dut_req_int_en  = 1'b1;
    dut_req_int_op  = {1'b1, fpu_int_op[1:0]}; // 4=DIV, 5=DIVU, 6=REM, 7=REMU
    dut_req_iw      = fpu_req_iw;
    dut_req_rm      = 3'd0;
    dut_req_fp80_pc = 2'b11;
    dut_req_c       = 64'd0;
    dut_req_a_hi16  = 16'd0;
    dut_req_b_hi16  = 16'd0;
    dut_req_c_hi16  = 16'd0;
    if (!fpu_div_edge_sel) begin
      // Arbitrary dividend, divisor == 0 (for 64b or 32b *W)
      dut_req_a = fpu_req_a;
      dut_req_b = fpu_req_iw ? {fpu_req_b[63:32], 32'd0} : 64'd0;
    end else begin
      // Signed overflow: INT64_MIN / -1 or INT32_MIN / -1 (signed DIV/REM only)
      assume (!fpu_int_op[0]); // 4=DIV, 6=REM
      dut_req_a = fpu_req_iw ? {fpu_req_a[63:32], 32'h8000_0000} : 64'h8000_0000_0000_0000;
      dut_req_b = fpu_req_iw ? {fpu_req_b[63:32], 32'hFFFF_FFFF} : 64'hFFFF_FFFF_FFFF_FFFF;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      issued_q     <= 1'b0;
      cyc_cnt_q    <= 7'd0;
      cap_a_q      <= 64'd0;
      cap_iw_q     <= 1'b0;
      cap_int_op_q <= 3'd4;
      cap_edge_q   <= 1'b0;
    end else begin
      if (dut_req_valid && dut_req_ready) begin
        issued_q     <= 1'b1;
        cyc_cnt_q    <= 7'd1;
        cap_a_q      <= dut_req_a;
        cap_iw_q     <= dut_req_iw;
        cap_int_op_q <= dut_req_int_op;
        cap_edge_q   <= fpu_div_edge_sel;
      end else if (issued_q && !dut_res_valid) begin
        cyc_cnt_q <= cyc_cnt_q + 7'd1;
      end
      if (f_past_valid && !rst && dut_res_valid) begin
        // Strictly constant-time Zkt latency = 33 cycles (Radix-4) even on div-by-0!
        assert (cyc_cnt_q      == 7'd33);
        assert (dut_res_fflags == 5'd0);
        assert (dut_res_hi16   == 16'd0);
        if (!cap_edge_q) begin
          // Div-by-zero RISC-V exact semantics
          if (!cap_int_op_q[1]) begin // DIV / DIVU
            assert (dut_res_data == 64'hFFFF_FFFF_FFFF_FFFF);
          end else begin              // REM / REMU
            assert (dut_res_data == (cap_iw_q ? {{32{cap_a_q[31]}}, cap_a_q[31:0]} : cap_a_q));
          end
        end else begin
          // Signed overflow RISC-V exact semantics
          if (!cap_int_op_q[1]) begin // DIV
            assert (dut_res_data == (cap_iw_q ? 64'hFFFF_FFFF_8000_0000 : 64'h8000_0000_0000_0000));
          end else begin              // REM
            assert (dut_res_data == 64'd0);
          end
        end
`ifdef FORMAL_COVER
        cover (!cap_edge_q && !cap_int_op_q[1]);
        cover ( cap_edge_q && !cap_int_op_q[1]);
`endif
      end
    end
  end
`endif
`endif

endmodule : w4_v31_fp80_fpu_formal

`resetall
`default_nettype wire
