// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- 2-Stage II=1 Output-Lane Aligned Frontend
// Micro-State Primitives & O(1) 4-Slot Checkpoint / Rollback Engine
// (`rtl/core/chimera/mosaic_chimera_microstate.sv`)
// ============================================================================
// Pipelined 2-stage `II=1` architecture (`S1: Delay-Slot Reorder -> S2:
// Circular Stack-RAT + Predicate Shift + O(1) Checkpoint`) sized for <= 26 kGE
// and >= 240 MHz SS on 55nm 9T SVT (1 full 4-wide bundle EVERY cycle):
//
//   - Stage 1 (Single-Beat Delay-Slot Reorder Controller, `defer_ctrl_q`):
//     * One-hot `optr_oh[4:0]` control routing -> 1-level one-hot 5:1 output
//       muxes capturing the accepted reordered bundle into `s1_*_q`.
//     * Emits immediate `consumed_mask_o` for fetch-buffer advancement.
//     * P0-3 (Branch-in-Delay-Slot Safety): detects back-to-back branches
//       `[B1, B2, ...]` when `defer_valid == 1`, asserts explicit
//       `out_bd_illegal_slot_o` on `{B1, B2}` in program order, and halts.
//     * P1-3 (Partial Backpressure): `out_accept_cnt_i[2:0]` (`0..4`, default
//       `4`) splits `{delay_insn, branch}` cleanly using `defer_bd_done_q`.
//   - Stage 2 (Output-Lane Aligned Circular Stack-RAT & Predicate Shift):
//     * Drives ALL bundle outputs (`out_valid_o, out_pc_o, out_payload_o,
//       bd_slot_o, bd_branch_pc_o, out_bd_illegal_slot_o, srat_*_o,
//       out_pred_*_o`) in exact lockstep on the reordered output stream.
//     * P0-4 & P1-3: `ckpt_save_lane_i` indexes REORDERED OUTPUT LANES (`0..3`)
//       of the Stage-2 bundle and is strictly gated by `advance_i` (when
//       `advance_i == 0`, snapshots committed pre-Stage-2 state).
//     * P2-2: Strictly masks unused upper predicate mask bits on load and
//       forces `pred_mask_q == 8'd0` & `pred_cond_q == 4'd0` at `pred_cnt == 0`.
//     * `ckpt_restore_i` / `flush_i` atomically squash `s1_valid_q` and
//       restore both Stage-1 (`defer_*_q`) and Stage-2 (`srat`/`pred`) state.
//
// Strictly R01-clean (zero external ISA identifiers or opcode constants),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutant (NEVER set in shipping builds):
//   - MOSAIC_USTATE_MUTANT_CKPT_CORRUPT : corrupts state on checkpoint restore
// ============================================================================

`ifndef MOSAIC_CHIMERA_MICROSTATE_SV_
`define MOSAIC_CHIMERA_MICROSTATE_SV_

`resetall
`default_nettype none

module mosaic_chimera_microstate #(
    parameter int unsigned LANES     = 4,
    parameter int unsigned NUM_CKPT  = 4,
    parameter int unsigned PC_W      = 64,
    parameter int unsigned PAYLOAD_W = 64,
    localparam int unsigned CKPT_W   = (NUM_CKPT <= 1) ? 1 : $clog2(NUM_CKPT),
    localparam int unsigned LANE_W   = (LANES <= 1) ? 1 : $clog2(LANES)
) (
    input  logic                              clk_i,
    input  logic                              rst_n_i,

    // Pipeline advance, partial output backpressure, & O(1) checkpoint/rollback
    input  logic                              advance_i,
    input  logic                              flush_i,
    input  logic [2:0]                        out_accept_cnt_i    = 3'd4,
    input  logic                              ckpt_save_i,
    input  logic [CKPT_W-1:0]                 ckpt_save_id_i,
    input  logic                              ckpt_save_lane_en_i = 1'b0,
    input  logic [LANE_W-1:0]                 ckpt_save_lane_i    = '0,
    input  logic                              ckpt_restore_i,
    input  logic [CKPT_W-1:0]                 ckpt_restore_id_i,

    // Optional committed Stack-RAT update (for full-flush recovery)
    input  logic                              srat_cmt_we_i       = 1'b0,
    input  logic [2:0]                        srat_cmt_top_i      = 3'd0,
    input  logic [15:0]                       srat_cmt_tag_word_i = 16'hFFFF,
    input  logic [7:0][2:0]                   srat_cmt_reg_map_i  = '0,

    // 4-wide decode bundle inputs (Stage 1)
    input  logic [LANES-1:0]                  lane_valid_i,

    // Primitive 1: Circular Stack-RAT per-input-lane commands & Stage-2 per-output-lane lookups
    input  logic [LANES-1:0][2:0]             srat_op_i,
    input  logic [LANES-1:0][2:0]             srat_idx_i,
    input  logic [LANES-1:0][1:0]             srat_tag_i,
    input  logic [LANES-1:0][2:0]             srat_src0_idx_i,
    input  logic [LANES-1:0][2:0]             srat_src1_idx_i,
    output logic [LANES-1:0][2:0]             srat_src0_phys_o,
    output logic [LANES-1:0][2:0]             srat_src1_phys_o,
    output logic [LANES-1:0][2:0]             srat_dst_phys_o,
    output logic [LANES-1:0][1:0]             srat_src0_tag_o,
    output logic [2:0]                        srat_top_o,
    output logic [15:0]                       srat_tag_word_o,
    output logic [7:0][2:0]                   srat_reg_map_o,

    // Primitive 2: Short-Window Predicate Shift Register per-input-lane load & Stage-2 outputs
    input  logic [LANES-1:0]                  pred_load_i,
    input  logic [LANES-1:0][2:0]             pred_load_cnt_i,
    input  logic [LANES-1:0][7:0]             pred_load_mask_i,
    input  logic [LANES-1:0][3:0]             pred_load_cond_i,
    output logic [LANES-1:0]                  out_pred_en_o,
    output logic [LANES-1:0][3:0]             out_pred_cond_o,
    output logic [LANES-1:0]                  out_pred_pol_o,
    output logic [7:0]                        pred_mask_o,
    output logic [2:0]                        pred_cnt_o,
    output logic [3:0]                        pred_cond_o,

    // Primitive 3: Single-Beat Delay-Slot Reorder Controller
    input  logic                              has_delay_slot_i,
    input  logic [LANES-1:0]                  in_is_branch_i,
    input  logic [LANES-1:0][PC_W-1:0]        in_pc_i,
    input  logic [LANES-1:0][PAYLOAD_W-1:0]   in_payload_i,
    output logic [LANES-1:0]                  consumed_mask_o,
    output logic [LANES-1:0]                  out_valid_o,
    output logic [LANES-1:0][PC_W-1:0]        out_pc_o,
    output logic [LANES-1:0][PAYLOAD_W-1:0]   out_payload_o,
    output logic [LANES-1:0]                  bd_slot_o,
    output logic [LANES-1:0][PC_W-1:0]        bd_branch_pc_o,
    output logic [LANES-1:0]                  out_bd_illegal_slot_o,
    output logic                              defer_valid_o,
    output logic                              defer_bd_done_o,
    output logic [PC_W-1:0]                   defer_pc_o,
    output logic [PAYLOAD_W-1:0]              defer_payload_o
);

  // Stack-RAT opcodes (3'd0 = NOP)
  localparam logic [2:0] SRAT_PUSH    = 3'd1;
  localparam logic [2:0] SRAT_POP     = 3'd2;
  localparam logic [2:0] SRAT_SWAP    = 3'd3;
  localparam logic [2:0] SRAT_SET_TAG = 3'd4;

  // 5-bit one-hot source encoding: bit 0..3 = input lane 0..3, bit 4 = defer_q, 0 = none
  localparam logic [4:0] OH_NONE  = 5'b00000;
  localparam logic [4:0] OH_DEFER = 5'b10000;

  localparam int unsigned SRAT_ATTR_W = 14; // {op[2:0], idx[2:0], tag[1:0], src0[2:0], src1[2:0]}
  localparam int unsigned PRED_ATTR_W = 16; // {load, cnt[2:0], mask[7:0], cond[3:0]}

  function automatic logic [7:0][2:0] id_reg_map();
    logic [7:0][2:0] m;
    for (int i = 0; i < 8; i = i + 1) begin
      m[i] = 3'(i);
    end
    return m;
  endfunction

  // P2-2: Strictly mask off unused upper predicate mask bits >= cnt
  function automatic logic [7:0] mask_pred_by_cnt(
      input logic [7:0] raw_mask,
      input logic [2:0] cnt
  );
    logic [7:0] m;
    m = 8'd0;
    for (int b = 0; b < 8; b = b + 1) begin
      if (4'(b) < {1'b0, cnt}) begin
        m[b] = raw_mask[b];
      end
    end
    return m;
  endfunction

  // 1-level one-hot 5:1 mux helpers
  function automatic logic [PC_W-1:0] mux_oh_pc(
      input logic [4:0]                 oh,
      input logic [LANES-1:0][PC_W-1:0] in_v,
      input logic [PC_W-1:0]            def_v
  );
    return ({PC_W{oh[0]}} & in_v[0]) |
           ({PC_W{oh[1]}} & in_v[1]) |
           ({PC_W{oh[2]}} & in_v[2]) |
           ({PC_W{oh[3]}} & in_v[3]) |
           ({PC_W{oh[4]}} & def_v);
  endfunction

  function automatic logic [PAYLOAD_W-1:0] mux_oh_pay(
      input logic [4:0]                      oh,
      input logic [LANES-1:0][PAYLOAD_W-1:0] in_v,
      input logic [PAYLOAD_W-1:0]            def_v
  );
    return ({PAYLOAD_W{oh[0]}} & in_v[0]) |
           ({PAYLOAD_W{oh[1]}} & in_v[1]) |
           ({PAYLOAD_W{oh[2]}} & in_v[2]) |
           ({PAYLOAD_W{oh[3]}} & in_v[3]) |
           ({PAYLOAD_W{oh[4]}} & def_v);
  endfunction

  function automatic logic [SRAT_ATTR_W-1:0] mux_oh_srat(
      input logic [4:0]                        oh,
      input logic [LANES-1:0][SRAT_ATTR_W-1:0] in_v,
      input logic [SRAT_ATTR_W-1:0]            def_v
  );
    return ({SRAT_ATTR_W{oh[0]}} & in_v[0]) |
           ({SRAT_ATTR_W{oh[1]}} & in_v[1]) |
           ({SRAT_ATTR_W{oh[2]}} & in_v[2]) |
           ({SRAT_ATTR_W{oh[3]}} & in_v[3]) |
           ({SRAT_ATTR_W{oh[4]}} & def_v);
  endfunction

  function automatic logic [PRED_ATTR_W-1:0] mux_oh_pred(
      input logic [4:0]                        oh,
      input logic [LANES-1:0][PRED_ATTR_W-1:0] in_v,
      input logic [PRED_ATTR_W-1:0]            def_v
  );
    return ({PRED_ATTR_W{oh[0]}} & in_v[0]) |
           ({PRED_ATTR_W{oh[1]}} & in_v[1]) |
           ({PRED_ATTR_W{oh[2]}} & in_v[2]) |
           ({PRED_ATTR_W{oh[3]}} & in_v[3]) |
           ({PRED_ATTR_W{oh[4]}} & def_v);
  endfunction

  // -------------------------------------------------------------------------
  // Active Micro-State Registers (Stage 1 `defer_*_q` & Stage 2 `srat/pred`)
  // -------------------------------------------------------------------------
  logic [2:0]              top_q;
  logic [2:0]              top_swap_n_q; // inverted-polarity replica splits fanout & blocks opt_merge
  logic [15:0]             tag_word_q;
  logic [7:0][2:0]         reg_map_q;

  logic [7:0]              pred_mask_q;
  logic [2:0]              pred_cnt_q;
  logic [3:0]              pred_cond_q;

  // Stage-1 active deferred branch (inverted-polarity replica prevents opt_merge!)
  logic                    defer_valid_q;
  logic                    defer_valid_ctrl_n_q;
  logic                    defer_bd_done_q;
  logic [PC_W-1:0]         defer_pc_q;
  logic [PAYLOAD_W-1:0]    defer_payload_q;
  logic [SRAT_ATTR_W-1:0]  defer_srat_q;
  logic [PRED_ATTR_W-1:0]  defer_pred_q;

  // Stage-1 -> Stage-2 pipeline registers (inverted-polarity replica prevents opt_merge!)
  logic [LANES-1:0]                  s1_valid_q;
  logic [LANES-1:0]                  s1_valid_srat_n_q;
  logic [LANES-1:0]                  s1_bd_q;
  logic [LANES-1:0]                  s1_illegal_q;
  logic [LANES-1:0][PC_W-1:0]        s1_pc_q;
  logic [LANES-1:0][PAYLOAD_W-1:0]   s1_payload_q;
  logic [LANES-1:0][SRAT_ATTR_W-1:0] s1_srat_q;
  logic [LANES-1:0][PRED_ATTR_W-1:0] s1_pred_q;

  // Stage-1 pre-decoded Stack-RAT controls & bundle-relative top offsets (balanced S1/S2!)
  logic [LANES-1:0]                  s1_is_push_q;
  logic [LANES-1:0]                  s1_is_pop_q;
  logic [LANES-1:0]                  s1_do_swap_q;
  logic [LANES-1:0]                  s1_is_settag_q;
  logic [LANES-1:0]                  s1_op_push_q;
  logic [3:1][2:0]                   s1_rel_top_q;
  logic [2:0]                        s1_rel_end_q;

  // Pre-Stage-2 committed `defer` snapshot (used ONLY if ckpt_save when advance_i==0)
  logic                    s2_pre_def_v_q;
  logic                    s2_pre_def_bd_q;
  logic [PC_W-1:0]         s2_pre_def_pc_q;
  logic [PAYLOAD_W-1:0]    s2_pre_def_pay_q;
  logic [SRAT_ATTR_W-1:0]  s2_pre_def_srat_q;
  logic [PRED_ATTR_W-1:0]  s2_pre_def_pred_q;

  // Committed architectural Stack-RAT snapshot (for full flush recovery)
  logic [2:0]              cmt_top_q;
  logic [15:0]             cmt_tag_word_q;
  logic [7:0][2:0]         cmt_reg_map_q;

  // 4-slot O(1) checkpoint bank covering all 3 primitives
  logic [NUM_CKPT-1:0][2:0]              ckpt_top_q;
  logic [NUM_CKPT-1:0][15:0]             ckpt_tag_word_q;
  logic [NUM_CKPT-1:0][7:0][2:0]         ckpt_reg_map_q;
  logic [NUM_CKPT-1:0][7:0]              ckpt_pred_mask_q;
  logic [NUM_CKPT-1:0][2:0]              ckpt_pred_cnt_q;
  logic [NUM_CKPT-1:0][3:0]              ckpt_pred_cond_q;
  logic [NUM_CKPT-1:0]                   ckpt_defer_valid_q;
  logic [NUM_CKPT-1:0]                   ckpt_defer_bd_done_q;
  logic [NUM_CKPT-1:0][PC_W-1:0]         ckpt_defer_pc_q;
  logic [NUM_CKPT-1:0][PAYLOAD_W-1:0]    ckpt_defer_payload_q;
  logic [NUM_CKPT-1:0][SRAT_ATTR_W-1:0]  ckpt_defer_srat_q;
  logic [NUM_CKPT-1:0][PRED_ATTR_W-1:0]  ckpt_defer_pred_q;

  assign srat_top_o      = top_q;
  assign srat_tag_word_o = tag_word_q;
  assign srat_reg_map_o  = reg_map_q;
  assign pred_mask_o     = pred_mask_q;
  assign pred_cnt_o      = pred_cnt_q;
  assign pred_cond_o     = pred_cond_q;
  assign defer_valid_o   = defer_valid_q;
  assign defer_bd_done_o = defer_bd_done_q;
  assign defer_pc_o      = defer_valid_q ? defer_pc_q      : '0;
  assign defer_payload_o = defer_valid_q ? defer_payload_q : '0;

  // Pack per-input-lane Stack-RAT & predicate attributes
  logic [LANES-1:0][SRAT_ATTR_W-1:0] in_srat_attr_w;
  logic [LANES-1:0][PRED_ATTR_W-1:0] in_pred_attr_w;

  always_comb begin : comb_pack_in_attrs
    for (int l = 0; l < int'(LANES); l = l + 1) begin
      in_srat_attr_w[l] = {srat_op_i[l], srat_idx_i[l], srat_tag_i[l],
                           srat_src0_idx_i[l], srat_src1_idx_i[l]};
      in_pred_attr_w[l] = {pred_load_i[l], pred_load_cnt_i[l],
                           pred_load_mask_i[l], pred_load_cond_i[l]};
    end
  end

  // -------------------------------------------------------------------------
  // STAGE 1: Delay-Slot Reorder Control & 1-Level One-Hot Output Muxing
  // (~11 gate levels -> ~2.6 ns SS!)
  // -------------------------------------------------------------------------
  logic [LANES-1:0][4:0]       s1_oh_c;
  logic [LANES-1:0]            s1_v_acc_c;
  logic [LANES-1:0]            s1_bd_c;
  logic [LANES-1:0]            s1_illegal_c;

  logic [4:0]                  def_next_oh_c;
  logic                        def_next_bd_done_c;
  logic [LANES-1:0]            eff_consumed_c;

  always_comb begin : comb_s1_delay_ctrl
    logic                        cur_dv;
    logic                        cur_bd_done;
    logic [4:0]                  cur_doh;
    logic [4:0]                  optr_oh;
    logic                        stalled;
    logic [LANES-1:0]            cons_acc;
    logic [4:0]                  l_oh;
    logic [LANES-1:0]            raw_v;
    logic [LANES-1:0][4:0]       def_after_oh;
    logic [LANES-1:0]            def_after_bd;
    logic [LANES-1:0][LANES-1:0] in_cons_after;
    logic [LANES-1:0]            acc_lt;
    logic [LANES-1:0]            acc_last_oh;
    logic                        is_trunc;
    logic [2:0]                  nd_v_seen;

    s1_oh_c            = '0;
    s1_v_acc_c         = '0;
    s1_bd_c            = '0;
    s1_illegal_c       = '0;
    def_next_oh_c      = OH_NONE;
    def_next_bd_done_c = 1'b0;
    eff_consumed_c     = '0;

    // Depth-0 pre-decode of `out_accept_cnt_i` (zero post-loop binary encode/sub!)
    for (int s = 0; s < int'(LANES); s = s + 1) begin
      acc_lt[s]      = (3'(s) < out_accept_cnt_i);
      acc_last_oh[s] = (out_accept_cnt_i == 3'(s + 1));
    end

    cur_dv             = has_delay_slot_i ? !defer_valid_ctrl_n_q : 1'b0;
    cur_bd_done        = has_delay_slot_i ? (!defer_valid_ctrl_n_q && defer_bd_done_q) : 1'b0;
    cur_doh            = cur_dv ? OH_DEFER : OH_NONE;
    optr_oh            = 5'b00001;
    stalled            = 1'b0;
    cons_acc           = '0;
    l_oh               = 5'b00000;
    raw_v              = '0;
    def_after_oh       = '0;
    def_after_bd       = '0;
    in_cons_after      = '0;
    is_trunc           = 1'b0;
    nd_v_seen          = 3'd0;

    if (!has_delay_slot_i) begin
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        if (lane_valid_i[l] && (nd_v_seen < out_accept_cnt_i)) begin
          s1_v_acc_c[l]     = 1'b1;
          s1_oh_c[l][l]     = 1'b1;
          eff_consumed_c[l] = 1'b1;
          nd_v_seen         = nd_v_seen + 3'd1;
        end
      end
      def_next_oh_c      = OH_NONE;
      def_next_bd_done_c = 1'b0;
    end else begin
      // Step 0: Drain pre-completed held branch (`defer_bd_done_q`) at slot 0
      if (cur_dv && cur_bd_done) begin
        raw_v[0]         = 1'b1;
        s1_oh_c[0]       = OH_DEFER;
        s1_bd_c[0]       = 1'b0;
        s1_illegal_c[0]  = 1'b0;
        def_after_oh[0]  = OH_NONE;
        def_after_bd[0]  = 1'b0;
        in_cons_after[0] = '0;
        cur_dv           = 1'b0;
        cur_bd_done      = 1'b0;
        cur_doh          = OH_NONE;
        optr_oh          = 5'b00010;
      end

      // Step 1: One-hot `optr_oh` routing across input lanes 0..3
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        l_oh    = 5'b00000;
        l_oh[l] = 1'b1;

        if (lane_valid_i[l] && !stalled) begin
          if (cur_dv) begin
            if (in_is_branch_i[l]) begin
              // P0-3: Illegal branch inside delay slot -> emit {B1, B2} & halt!
              if (|optr_oh[2:0]) begin
                for (int s = 0; s < 3; s = s + 1) begin
                  if (optr_oh[s]) begin
                    raw_v[s]           = 1'b1;
                    s1_oh_c[s]         = cur_doh;
                    s1_bd_c[s]         = 1'b0;
                    s1_illegal_c[s]    = 1'b1;
                    def_after_oh[s]    = OH_NONE;
                    def_after_bd[s]    = 1'b0;
                    in_cons_after[s]   = cons_acc;

                    raw_v[s + 1]       = 1'b1;
                    s1_oh_c[s + 1]     = l_oh;
                    s1_bd_c[s + 1]     = 1'b1;
                    s1_illegal_c[s+1]  = 1'b1;
                    def_after_oh[s+1]  = OH_NONE;
                    def_after_bd[s+1]  = 1'b0;
                    in_cons_after[s+1] = cons_acc | l_oh[LANES-1:0];
                  end
                end
                cons_acc[l] = 1'b1;
                optr_oh     = {optr_oh[2:0], 2'b00};
                cur_dv      = 1'b0;
                cur_doh     = OH_NONE;
                stalled     = 1'b1;
              end else begin
                stalled = 1'b1;
              end
            end else begin
              // Normal delay-slot reorder: emit {D (bd=1), B}
              if (|optr_oh[2:0]) begin
                cons_acc[l] = 1'b1;
                for (int s = 0; s < 3; s = s + 1) begin
                  if (optr_oh[s]) begin
                    raw_v[s]           = 1'b1;
                    s1_oh_c[s]         = l_oh;
                    s1_bd_c[s]         = 1'b1;
                    s1_illegal_c[s]    = 1'b0;
                    def_after_oh[s]    = cur_doh;
                    def_after_bd[s]    = 1'b1;
                    in_cons_after[s]   = cons_acc;

                    raw_v[s + 1]       = 1'b1;
                    s1_oh_c[s + 1]     = cur_doh;
                    s1_bd_c[s + 1]     = 1'b0;
                    s1_illegal_c[s+1]  = 1'b0;
                    def_after_oh[s+1]  = OH_NONE;
                    def_after_bd[s+1]  = 1'b0;
                    in_cons_after[s+1] = cons_acc;
                  end
                end
                optr_oh  = {optr_oh[2:0], 2'b00};
                cur_dv   = 1'b0;
                cur_doh  = OH_NONE;
              end else begin
                stalled = 1'b1;
              end
            end
          end else if (in_is_branch_i[l]) begin
            cur_dv      = 1'b1;
            cur_bd_done = 1'b0;
            cur_doh     = l_oh;
            cons_acc[l] = 1'b1;
          end else begin
            if (!optr_oh[4]) begin
              cons_acc[l] = 1'b1;
              for (int s = 0; s < 4; s = s + 1) begin
                if (optr_oh[s]) begin
                  raw_v[s]         = 1'b1;
                  s1_oh_c[s]       = l_oh;
                  s1_bd_c[s]       = 1'b0;
                  s1_illegal_c[s]  = 1'b0;
                  def_after_oh[s]  = OH_NONE;
                  def_after_bd[s]  = 1'b0;
                  in_cons_after[s] = cons_acc;
                end
              end
              optr_oh = {optr_oh[3:0], 1'b0};
            end else begin
              stalled = 1'b1;
            end
          end
        end
      end

      // 1-level partial-accept selection using pre-decoded `acc_lt` & `acc_last_oh`!
      s1_v_acc_c = raw_v & acc_lt;
      is_trunc   = |(raw_v & ~acc_lt);

      if (out_accept_cnt_i == 3'd0) begin
        eff_consumed_c     = '0;
        def_next_oh_c      = !defer_valid_ctrl_n_q ? OH_DEFER : OH_NONE;
        def_next_bd_done_c = !defer_valid_ctrl_n_q ? defer_bd_done_q : 1'b0;
      end else if (is_trunc) begin
        eff_consumed_c     = '0;
        def_next_oh_c      = OH_NONE;
        def_next_bd_done_c = 1'b0;
        for (int s = 0; s < int'(LANES); s = s + 1) begin
          eff_consumed_c     = eff_consumed_c     | ({LANES{acc_last_oh[s]}} & in_cons_after[s]);
          def_next_oh_c      = def_next_oh_c      | ({5{acc_last_oh[s]}}     & def_after_oh[s]);
          def_next_bd_done_c = def_next_bd_done_c | (acc_last_oh[s]          & def_after_bd[s]);
        end
      end else begin
        eff_consumed_c     = cons_acc;
        def_next_oh_c      = cur_dv ? cur_doh : OH_NONE;
        def_next_bd_done_c = cur_dv ? cur_bd_done : 1'b0;
      end
    end
  end

  assign consumed_mask_o = eff_consumed_c;

  // Stage-1 flat 1-level one-hot muxes feeding `s1_*_q` & `defer_*_q`
  logic [LANES-1:0][PC_W-1:0]        s1_pc_next_c;
  logic [LANES-1:0][PAYLOAD_W-1:0]   s1_pay_next_c;
  logic [LANES-1:0][SRAT_ATTR_W-1:0] s1_srat_next_c;
  logic [LANES-1:0][PRED_ATTR_W-1:0] s1_pred_next_c;

  logic                              defer_valid_next_c;
  logic                              defer_bd_done_next_c;
  logic [PC_W-1:0]                   defer_pc_next_c;
  logic [PAYLOAD_W-1:0]              defer_pay_next_c;
  logic [SRAT_ATTR_W-1:0]            defer_srat_next_c;
  logic [PRED_ATTR_W-1:0]            defer_pred_next_c;

  always_comb begin : comb_s1_mux
    for (int o = 0; o < int'(LANES); o = o + 1) begin
      s1_pc_next_c[o]   = mux_oh_pc(s1_oh_c[o], in_pc_i, defer_pc_q);
      s1_pay_next_c[o]  = mux_oh_pay(s1_oh_c[o], in_payload_i, defer_payload_q);
      s1_srat_next_c[o] = mux_oh_srat(s1_oh_c[o], in_srat_attr_w, defer_srat_q);
      s1_pred_next_c[o] = mux_oh_pred(s1_oh_c[o], in_pred_attr_w, defer_pred_q);
    end
  end

  // Stage-1 pre-decode of Stack-RAT ops BEFORE the 158b `s1_oh_c` mux +
  // early lane-0..1 delta with 5:1 one-hot late select (R2-P2-2: >=225 MHz SS!)
  logic [4:0]            src_op_push_c;
  logic [4:0]            src_op_pop_c;
  logic [4:0]            src_op_swap_c;
  logic [4:0]            src_op_settag_c;
  logic [LANES-1:0]      s1_is_push_next_c;
  logic [LANES-1:0]      s1_is_pop_next_c;
  logic [LANES-1:0]      s1_do_swap_next_c;
  logic [LANES-1:0]      s1_is_settag_next_c;
  logic [LANES-1:0]      s1_op_push_next_c;
  logic [3:1][2:0]       s1_rel_top_next_c;
  logic [2:0]            s1_rel_end_next_c;

  always_comb begin : comb_s1_srat_predec
    logic [2:0] d01;
    logic [2:0] d01_m2;
    logic [2:0] d01_m1;
    logic [2:0] d01_p1;
    logic [2:0] d01_p2;
    logic       u2, p2, u3, p3;
    logic       sel_m2, sel_m1, sel_p1, sel_p2, sel_0;
    logic       m_push;
    logic       m_pop;
    logic       m_swap;
    logic       m_settag;

    for (int l = 0; l < int'(LANES); l = l + 1) begin
      src_op_push_c[l]   = (srat_op_i[l] == SRAT_PUSH);
      src_op_pop_c[l]    = (srat_op_i[l] == SRAT_POP);
      src_op_swap_c[l]   = (srat_op_i[l] == SRAT_SWAP) && (srat_idx_i[l] != 3'd0);
      src_op_settag_c[l] = (srat_op_i[l] == SRAT_SET_TAG);
    end
    src_op_push_c[4]   = (defer_srat_q[13:11] == SRAT_PUSH);
    src_op_pop_c[4]    = (defer_srat_q[13:11] == SRAT_POP);
    src_op_swap_c[4]   = (defer_srat_q[13:11] == SRAT_SWAP) && (defer_srat_q[10:8] != 3'd0);
    src_op_settag_c[4] = (defer_srat_q[13:11] == SRAT_SET_TAG);

    m_push   = 1'b0;
    m_pop    = 1'b0;
    m_swap   = 1'b0;
    m_settag = 1'b0;

    for (int o = 0; o < int'(LANES); o = o + 1) begin
      m_push   = |(s1_oh_c[o] & src_op_push_c);
      m_pop    = |(s1_oh_c[o] & src_op_pop_c);
      m_swap   = |(s1_oh_c[o] & src_op_swap_c);
      m_settag = |(s1_oh_c[o] & src_op_settag_c);

      s1_op_push_next_c[o]   = m_push;
      s1_is_push_next_c[o]   = s1_v_acc_c[o] && m_push;
      s1_is_pop_next_c[o]    = s1_v_acc_c[o] && m_pop;
      s1_do_swap_next_c[o]   = s1_v_acc_c[o] && m_swap;
      s1_is_settag_next_c[o] = s1_v_acc_c[o] && m_settag;
    end

    // Early lane 0..1 delta + 5 parallel pre-offsets (-2..+2) -> 1-level late select for lanes 2..3!
    d01    = ({2'd0, s1_is_pop_next_c[0]}  + {2'd0, s1_is_pop_next_c[1]}) -
             ({2'd0, s1_is_push_next_c[0]} + {2'd0, s1_is_push_next_c[1]});
    d01_m2 = d01 - 3'd2;
    d01_m1 = d01 - 3'd1;
    d01_p1 = d01 + 3'd1;
    d01_p2 = d01 + 3'd2;

    u2     = s1_is_push_next_c[2];
    p2     = s1_is_pop_next_c[2];
    u3     = s1_is_push_next_c[3];
    p3     = s1_is_pop_next_c[3];

    s1_rel_top_next_c[1] = {s1_is_push_next_c[0], s1_is_push_next_c[0],
                            s1_is_push_next_c[0] | s1_is_pop_next_c[0]};
    s1_rel_top_next_c[2] = d01;
    s1_rel_top_next_c[3] = u2 ? d01_m1 : (p2 ? d01_p1 : d01);

    // 1-level 5:1 one-hot select for `s1_rel_end_next_c` (ZERO adders after lanes 2..3!)
    sel_m2 = u2 & u3;
    sel_m1 = (u2 & ~u3 & ~p3) | (u3 & ~u2 & ~p2);
    sel_p2 = p2 & p3;
    sel_p1 = (p2 & ~p3 & ~u3) | (p3 & ~p2 & ~u2);
    sel_0  = ~(sel_m2 | sel_m1 | sel_p1 | sel_p2);

    s1_rel_end_next_c = ({3{sel_m2}} & d01_m2) |
                        ({3{sel_m1}} & d01_m1) |
                        ({3{sel_0}}  & d01)    |
                        ({3{sel_p1}} & d01_p1) |
                        ({3{sel_p2}} & d01_p2);
  end

  assign defer_valid_next_c   = |def_next_oh_c;
  assign defer_bd_done_next_c = defer_valid_next_c && def_next_bd_done_c;
  assign defer_pc_next_c      = mux_oh_pc(def_next_oh_c, in_pc_i, defer_pc_q);
  assign defer_pay_next_c     = mux_oh_pay(def_next_oh_c, in_payload_i, defer_payload_q);
  assign defer_srat_next_c    = mux_oh_srat(def_next_oh_c, in_srat_attr_w, defer_srat_q);
  assign defer_pred_next_c    = mux_oh_pred(def_next_oh_c, in_pred_attr_w, defer_pred_q);

  // -------------------------------------------------------------------------
  // STAGE 2: Outputs, Circular Stack-RAT, Predicate Shift, & O(1) Checkpoint
  // `bd_branch_pc_o` derived directly from adjacent `s1_pc_q` / `defer_pc_q`!
  // -------------------------------------------------------------------------
  always_comb begin : comb_s2_outputs
    out_valid_o           = s1_valid_q;
    bd_slot_o             = s1_valid_q & s1_bd_q;
    out_bd_illegal_slot_o = s1_valid_q & s1_illegal_q;
    for (int o = 0; o < int'(LANES); o = o + 1) begin
      out_pc_o[o]       = s1_valid_q[o] ? s1_pc_q[o]      : '0;
      out_payload_o[o]  = s1_valid_q[o] ? s1_payload_q[o] : '0;
      if (s1_valid_q[o] && s1_bd_q[o]) begin
        if (s1_illegal_q[o] && (o > 0)) begin
          bd_branch_pc_o[o] = s1_pc_q[o - 1];
        end else if ((o < int'(LANES) - 1) && s1_valid_q[o + 1]) begin
          bd_branch_pc_o[o] = s1_pc_q[o + 1];
        end else begin
          bd_branch_pc_o[o] = defer_pc_q;
        end
      end else begin
        bd_branch_pc_o[o] = '0;
      end
    end
  end

  // Primitive 1 (Stage 2): Output-Lane Aligned Circular Stack-RAT
  logic [LANES-1:0][2:0]      srat_top_lane_c;
  logic [LANES-1:0][15:0]     srat_tag_lane_c;
  logic [LANES-1:0][7:0][2:0] srat_map_lane_c;
  logic [2:0]                 srat_top_next_c;
  logic [15:0]                srat_tag_next_c;
  logic [7:0][2:0]            srat_map_next_c;

  always_comb begin : comb_s2_stack_rat
    logic [2:0]            top_swap_c;
    logic [LANES-1:0][1:0] o_tag;
    logic [LANES-1:0][2:0] top_bef;
    logic [LANES-1:0][2:0] top_aft;
    logic [LANES-1:0][2:0] push_t;
    logic [LANES-1:0][2:0] tgt_i;
    logic [LANES-1:0][2:0] r0_i;
    logic [LANES-1:0][2:0] r1_i;
    logic [LANES-1:0][7:0] oh_top;
    logic [LANES-1:0][7:0] oh_push;
    logic [LANES-1:0][7:0] oh_tgt;

    logic [7:0][2:0]       cur_map;
    logic [15:0]           cur_tag;
    logic [2:0]            v_top;
    logic [2:0]            v_tgt;
    logic [1:0]            t_top;
    logic [1:0]            t_tgt;
    logic                  sel_to_top;
    logic                  sel_to_tgt;
    logic                  keep_e;

    top_swap_c = ~top_swap_n_q;
    o_tag      = '0;
    top_bef    = '0;
    top_aft    = '0;
    push_t     = '0;
    tgt_i      = '0;
    r0_i       = '0;
    r1_i       = '0;
    oh_top     = '0;
    oh_push    = '0;
    oh_tgt     = '0;

    cur_map    = reg_map_q;
    cur_tag    = tag_word_q;
    v_top      = 3'd0;
    v_tgt      = 3'd0;
    t_top      = 2'd0;
    t_tgt      = 2'd0;
    sel_to_top = 1'b0;
    sel_to_tgt = 1'b0;
    keep_e     = 1'b1;

    srat_src0_phys_o = '0;
    srat_src1_phys_o = '0;
    srat_dst_phys_o  = '0;
    srat_src0_tag_o  = '0;
    srat_top_lane_c  = '0;
    srat_tag_lane_c  = '0;
    srat_map_lane_c  = '0;

    // 1-adder parallel top/target/source offsets from pre-decoded Stage-1 relative indices!
    top_bef[0] = top_swap_c;
    top_bef[1] = top_swap_c + s1_rel_top_q[1];
    top_bef[2] = top_swap_c + s1_rel_top_q[2];
    top_bef[3] = top_swap_c + s1_rel_top_q[3];

    top_aft[0] = top_q + s1_rel_top_q[1];
    top_aft[1] = top_q + s1_rel_top_q[2];
    top_aft[2] = top_q + s1_rel_top_q[3];
    top_aft[3] = top_q + s1_rel_end_q;

    for (int o = 0; o < int'(LANES); o = o + 1) begin
      o_tag[o]           = s1_srat_q[o][7:6];
      push_t[o]          = top_bef[o] - 3'd1;
      tgt_i[o]           = top_bef[o] + s1_srat_q[o][10:8];
      r0_i[o]            = top_bef[o] + s1_srat_q[o][5:3];
      r1_i[o]            = top_bef[o] + s1_srat_q[o][2:0];
      oh_top[o]          = 8'd1 << top_bef[o];
      oh_push[o]         = {oh_top[o][0], oh_top[o][7:1]};
      oh_tgt[o]          = 8'd1 << tgt_i[o];
      srat_top_lane_c[o] = top_aft[o];
    end

    for (int o = 0; o < int'(LANES); o = o + 1) begin
      srat_src0_phys_o[o] = cur_map[r0_i[o]];
      srat_src1_phys_o[o] = cur_map[r1_i[o]];
      srat_dst_phys_o[o]  = s1_op_push_q[o] ? cur_map[push_t[o]] : cur_map[tgt_i[o]];
      srat_src0_tag_o[o]  = cur_tag[{r0_i[o], 1'b0} +: 2];

      v_top = cur_map[top_bef[o]];
      v_tgt = cur_map[tgt_i[o]];
      t_top = cur_tag[{top_bef[o], 1'b0} +: 2];
      t_tgt = cur_tag[{tgt_i[o], 1'b0} +: 2];

      for (int e = 0; e < 8; e = e + 1) begin
        sel_to_top = s1_do_swap_q[o] & oh_top[o][e];
        sel_to_tgt = s1_do_swap_q[o] & oh_tgt[o][e];
        keep_e     = ~(sel_to_top | sel_to_tgt);
        cur_map[e] = ({3{sel_to_top}} & v_tgt) |
                     ({3{sel_to_tgt}} & v_top) |
                     ({3{keep_e}}     & cur_map[e]);

        if (s1_is_push_q[o] && oh_push[o][e]) begin
          cur_tag[e*2 +: 2] = o_tag[o];
        end else if (s1_is_pop_q[o] && oh_top[o][e]) begin
          cur_tag[e*2 +: 2] = 2'b11;
        end else if (sel_to_top) begin
          cur_tag[e*2 +: 2] = t_tgt;
        end else if (sel_to_tgt) begin
          cur_tag[e*2 +: 2] = t_top;
        end else if (s1_is_settag_q[o] && oh_tgt[o][e]) begin
          cur_tag[e*2 +: 2] = o_tag[o];
        end
      end

      srat_map_lane_c[o] = cur_map;
      srat_tag_lane_c[o] = cur_tag;
    end

    // Invalid lanes in s1_valid_q are no-ops, so lane 3 ALWAYS holds exact post-bundle state!
    srat_top_next_c = srat_top_lane_c[LANES-1];
    srat_tag_next_c = srat_tag_lane_c[LANES-1];
    srat_map_next_c = srat_map_lane_c[LANES-1];
  end

  // Primitive 2 (Stage 2): Parallel Output-Lane Aligned Short-Window Predicate Shift
  // Replaces 4-serial decrement chain with parallel source-select + shift (~8 gate levels!)
  logic [LANES-1:0][7:0] pred_mask_lane_c;
  logic [LANES-1:0][2:0] pred_cnt_lane_c;
  logic [LANES-1:0][3:0] pred_cond_lane_c;
  logic [7:0]            pred_mask_next_c;
  logic [2:0]            pred_cnt_next_c;
  logic [3:0]            pred_cond_next_c;

  always_comb begin : comb_s2_pred_shift
    logic [LANES-1:0]      p_v;
    logic [LANES-1:0]      p_ld;
    logic [LANES-1:0]      p_cons;
    logic [LANES-1:0][2:0] ld_cnt;
    logic [LANES-1:0][7:0] ld_mask;
    logic [LANES-1:0][3:0] ld_cond;
    logic [2:0]            src_cnt_b;
    logic [7:0]            src_mask_b;
    logic [3:0]            src_cond_b;
    logic [2:0]            sh_b;
    logic [2:0]            src_cnt_a;
    logic [7:0]            src_mask_a;
    logic [3:0]            src_cond_a;
    logic [2:0]            sh_a;
    logic                  rem_gt0;

    for (int o = 0; o < int'(LANES); o = o + 1) begin
      p_v[o]     = !s1_valid_srat_n_q[o];
      p_ld[o]    = p_v[o] && s1_pred_q[o][15];
      p_cons[o]  = p_v[o] && !s1_pred_q[o][15];
      ld_cnt[o]  = s1_pred_q[o][14:12];
      ld_mask[o] = mask_pred_by_cnt(s1_pred_q[o][11:4], s1_pred_q[o][14:12]);
      ld_cond[o] = (s1_pred_q[o][14:12] == 3'd0) ? 4'd0 : s1_pred_q[o][3:0];
    end

    out_pred_en_o    = '0;
    out_pred_cond_o  = '0;
    out_pred_pol_o   = '0;
    pred_mask_lane_c = '0;
    pred_cnt_lane_c  = '0;
    pred_cond_lane_c = '0;

    for (int o = 0; o < int'(LANES); o = o + 1) begin
      // 1) State immediately BEFORE lane `o` (for out_pred_*_o[o])
      src_cnt_b  = pred_cnt_q;
      src_mask_b = pred_mask_q;
      src_cond_b = pred_cond_q;
      sh_b       = 3'd0;
      for (int k = 0; k < o; k = k + 1) begin
        if (p_ld[k]) begin
          src_cnt_b  = ld_cnt[k];
          src_mask_b = ld_mask[k];
          src_cond_b = ld_cond[k];
          sh_b       = 3'd0;
        end else if (p_cons[k]) begin
          sh_b = sh_b + 3'd1;
        end
      end

      if (p_cons[o] && (src_cnt_b > sh_b)) begin
        out_pred_en_o[o]   = 1'b1;
        out_pred_cond_o[o] = src_cond_b;
        out_pred_pol_o[o]  = src_mask_b[sh_b];
      end

      // 2) State immediately AFTER lane `o` (for pred_*_lane_c[o] + P2-2 zero residue)
      if (p_ld[o]) begin
        src_cnt_a  = ld_cnt[o];
        src_mask_a = ld_mask[o];
        src_cond_a = ld_cond[o];
        sh_a       = 3'd0;
      end else begin
        src_cnt_a  = src_cnt_b;
        src_mask_a = src_mask_b;
        src_cond_a = src_cond_b;
        sh_a       = sh_b + {2'd0, p_cons[o]};
      end

      rem_gt0 = (src_cnt_a > sh_a);
      if (rem_gt0) begin
        pred_cnt_lane_c[o]  = src_cnt_a - sh_a;
        pred_mask_lane_c[o] = src_mask_a >> sh_a;
        pred_cond_lane_c[o] = src_cond_a;
      end else begin
        pred_cnt_lane_c[o]  = 3'd0;
        pred_mask_lane_c[o] = 8'd0;
        pred_cond_lane_c[o] = 4'd0;
      end
    end

    pred_mask_next_c = pred_mask_lane_c[LANES-1];
    pred_cnt_next_c  = pred_cnt_lane_c[LANES-1];
    pred_cond_next_c = pred_cond_lane_c[LANES-1];
  end

  // -------------------------------------------------------------------------
  // Stage-2 Output-Lane Indexed Checkpoint Selection (P0-4 + P1-3)
  // -------------------------------------------------------------------------
  logic [2:0]              save_top_c;
  logic [15:0]             save_tag_c;
  logic [7:0][2:0]         save_map_c;
  logic [7:0]              save_pmask_c;
  logic [2:0]              save_pcnt_c;
  logic [3:0]              save_pcond_c;
  logic                    save_dv_c;
  logic                    save_dbd_c;
  logic [PC_W-1:0]         save_dpc_c;
  logic [PAYLOAD_W-1:0]    save_dpay_c;
  logic [SRAT_ATTR_W-1:0]  save_dsrat_c;
  logic [PRED_ATTR_W-1:0]  save_dpred_c;

  always_comb begin : comb_s2_ckpt_sel
    logic [LANE_W-1:0] sel_l;
    logic              lane_is_bd;
    logic              next_in_s1;
    logic [LANE_W-1:0] next_l;

    sel_l      = ckpt_save_lane_en_i ? ckpt_save_lane_i : LANE_W'(LANES - 1);
    lane_is_bd = s1_valid_q[ckpt_save_lane_i] && s1_bd_q[ckpt_save_lane_i] && !s1_illegal_q[ckpt_save_lane_i];
    next_l     = ckpt_save_lane_i + LANE_W'(1);
    next_in_s1 = (ckpt_save_lane_i < LANE_W'(LANES - 1)) && s1_valid_q[next_l];

    if (advance_i) begin
      save_top_c   = srat_top_lane_c[sel_l];
      save_tag_c   = srat_tag_lane_c[sel_l];
      save_map_c   = srat_map_lane_c[sel_l];
      save_pmask_c = pred_mask_lane_c[sel_l];
      save_pcnt_c  = pred_cnt_lane_c[sel_l];
      save_pcond_c = pred_cond_lane_c[sel_l];
    end else begin
      // P1-3: When advance_i == 0, ALWAYS snapshot committed pre-Stage-2 state!
      save_top_c   = top_q;
      save_tag_c   = tag_word_q;
      save_map_c   = reg_map_q;
      save_pmask_c = pred_mask_q;
      save_pcnt_c  = pred_cnt_q;
      save_pcond_c = pred_cond_q;
    end

    if (advance_i && ckpt_save_lane_en_i) begin
      // Defer state immediately after output lane `ckpt_save_lane_i` of Stage-2 bundle:
      // nonzero ONLY if this lane is a delay slot (pending branch at next_l or held in defer_q)!
      if (lane_is_bd) begin
        save_dv_c    = 1'b1;
        save_dbd_c   = 1'b1;
        save_dpc_c   = next_in_s1 ? s1_pc_q[next_l]      : defer_pc_q;
        save_dpay_c  = next_in_s1 ? s1_payload_q[next_l] : defer_payload_q;
        save_dsrat_c = next_in_s1 ? s1_srat_q[next_l]    : defer_srat_q;
        save_dpred_c = next_in_s1 ? s1_pred_q[next_l]    : defer_pred_q;
      end else begin
        save_dv_c    = 1'b0;
        save_dbd_c   = 1'b0;
        save_dpc_c   = '0;
        save_dpay_c  = '0;
        save_dsrat_c = '0;
        save_dpred_c = '0;
      end
    end else if (advance_i) begin
      // Full-bundle checkpoint after Stage-2 bundle -> `defer_*_q` holds exact post-bundle defer!
      save_dv_c    = defer_valid_q;
      save_dbd_c   = defer_bd_done_q;
      save_dpc_c   = defer_pc_q;
      save_dpay_c  = defer_payload_q;
      save_dsrat_c = defer_srat_q;
      save_dpred_c = defer_pred_q;
    end else begin
      // Stalled (`advance_i == 0`): snapshot pre-Stage-2 committed defer state!
      save_dv_c    = s2_pre_def_v_q;
      save_dbd_c   = s2_pre_def_bd_q;
      save_dpc_c   = s2_pre_def_pc_q;
      save_dpay_c  = s2_pre_def_pay_q;
      save_dsrat_c = s2_pre_def_srat_q;
      save_dpred_c = s2_pre_def_pred_q;
    end
  end

  // -------------------------------------------------------------------------
  // Data-Only Pipeline & Checkpoint Storage (NO Synchronous Reset Mux Overhead!)
  // Input-only `advance_i` enables avoid chaining Stage-1 comb outputs into FF-en!
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_microstate_data
    if (advance_i) begin
      s1_pc_q           <= s1_pc_next_c;
      s1_payload_q      <= s1_pay_next_c;
      s1_srat_q         <= s1_srat_next_c;
      s1_pred_q         <= s1_pred_next_c;
      s1_op_push_q      <= s1_op_push_next_c;
    end

    if (!flush_i && ckpt_restore_i) begin
`ifdef MOSAIC_USTATE_MUTANT_CKPT_CORRUPT
      defer_pc_q        <= ckpt_defer_pc_q[ckpt_restore_id_i] ^ {{(PC_W-1){1'b0}}, 1'b1};
      defer_payload_q   <= ckpt_defer_payload_q[ckpt_restore_id_i] ^ {{(PAYLOAD_W-1){1'b0}}, 1'b1};
      defer_srat_q      <= ckpt_defer_srat_q[ckpt_restore_id_i];
      defer_pred_q      <= ckpt_defer_pred_q[ckpt_restore_id_i];
      s2_pre_def_pc_q   <= ckpt_defer_pc_q[ckpt_restore_id_i] ^ {{(PC_W-1){1'b0}}, 1'b1};
      s2_pre_def_pay_q  <= ckpt_defer_payload_q[ckpt_restore_id_i] ^ {{(PAYLOAD_W-1){1'b0}}, 1'b1};
      s2_pre_def_srat_q <= ckpt_defer_srat_q[ckpt_restore_id_i];
      s2_pre_def_pred_q <= ckpt_defer_pred_q[ckpt_restore_id_i];
`else
      defer_pc_q        <= ckpt_defer_pc_q[ckpt_restore_id_i];
      defer_payload_q   <= ckpt_defer_payload_q[ckpt_restore_id_i];
      defer_srat_q      <= ckpt_defer_srat_q[ckpt_restore_id_i];
      defer_pred_q      <= ckpt_defer_pred_q[ckpt_restore_id_i];
      s2_pre_def_pc_q   <= ckpt_defer_pc_q[ckpt_restore_id_i];
      s2_pre_def_pay_q  <= ckpt_defer_payload_q[ckpt_restore_id_i];
      s2_pre_def_srat_q <= ckpt_defer_srat_q[ckpt_restore_id_i];
      s2_pre_def_pred_q <= ckpt_defer_pred_q[ckpt_restore_id_i];
`endif
    end else if (advance_i) begin
      defer_pc_q        <= defer_pc_next_c;
      defer_payload_q   <= defer_pay_next_c;
      defer_srat_q      <= defer_srat_next_c;
      defer_pred_q      <= defer_pred_next_c;
      s2_pre_def_pc_q   <= defer_pc_q;
      s2_pre_def_pay_q  <= defer_payload_q;
      s2_pre_def_srat_q <= defer_srat_q;
      s2_pre_def_pred_q <= defer_pred_q;
    end

    if (!flush_i && !ckpt_restore_i && ckpt_save_i) begin
      ckpt_defer_pc_q[ckpt_save_id_i]      <= save_dpc_c;
      ckpt_defer_payload_q[ckpt_save_id_i] <= save_dpay_c;
      ckpt_defer_srat_q[ckpt_save_id_i]    <= save_dsrat_c;
      ckpt_defer_pred_q[ckpt_save_id_i]    <= save_dpred_c;
    end
  end

  // -------------------------------------------------------------------------
  // Control & Micro-State Registers (Reset, Flush, O(1) Ckpt Save/Restore)
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_microstate_ctrl
    if (!rst_n_i) begin
      top_q                <= 3'd0;
      top_swap_n_q         <= 3'b111;
      tag_word_q           <= 16'hFFFF;
      reg_map_q            <= id_reg_map();
      pred_mask_q          <= 8'd0;
      pred_cnt_q           <= 3'd0;
      pred_cond_q          <= 4'd0;
      defer_valid_q        <= 1'b0;
      defer_valid_ctrl_n_q <= 1'b1;
      defer_bd_done_q      <= 1'b0;
      s2_pre_def_v_q       <= 1'b0;
      s2_pre_def_bd_q      <= 1'b0;
      s1_valid_q           <= '0;
      s1_valid_srat_n_q    <= '1;
      s1_bd_q              <= '0;
      s1_illegal_q         <= '0;
      s1_is_push_q         <= '0;
      s1_is_pop_q          <= '0;
      s1_do_swap_q         <= '0;
      s1_is_settag_q       <= '0;
      s1_rel_top_q         <= '0;
      s1_rel_end_q         <= 3'd0;

      cmt_top_q       <= 3'd0;
      cmt_tag_word_q  <= 16'hFFFF;
      cmt_reg_map_q   <= id_reg_map();

      for (int c = 0; c < int'(NUM_CKPT); c = c + 1) begin
        ckpt_top_q[c]           <= 3'd0;
        ckpt_tag_word_q[c]      <= 16'hFFFF;
        ckpt_reg_map_q[c]       <= id_reg_map();
        ckpt_pred_mask_q[c]     <= 8'd0;
        ckpt_pred_cnt_q[c]      <= 3'd0;
        ckpt_pred_cond_q[c]     <= 4'd0;
        ckpt_defer_valid_q[c]   <= 1'b0;
        ckpt_defer_bd_done_q[c] <= 1'b0;
      end
    end else begin
      if (srat_cmt_we_i) begin
        cmt_top_q      <= srat_cmt_top_i;
        cmt_tag_word_q <= srat_cmt_tag_word_i;
        cmt_reg_map_q  <= srat_cmt_reg_map_i;
      end

      if (flush_i) begin
        top_q                <= srat_cmt_we_i ? srat_cmt_top_i      : cmt_top_q;
        top_swap_n_q         <= ~(srat_cmt_we_i ? srat_cmt_top_i    : cmt_top_q);
        tag_word_q           <= srat_cmt_we_i ? srat_cmt_tag_word_i : cmt_tag_word_q;
        reg_map_q            <= srat_cmt_we_i ? srat_cmt_reg_map_i  : cmt_reg_map_q;
        pred_mask_q          <= 8'd0;
        pred_cnt_q           <= 3'd0;
        pred_cond_q          <= 4'd0;
        defer_valid_q        <= 1'b0;
        defer_valid_ctrl_n_q <= 1'b1;
        defer_bd_done_q      <= 1'b0;
        s2_pre_def_v_q       <= 1'b0;
        s2_pre_def_bd_q      <= 1'b0;
        s1_valid_q           <= '0;
        s1_valid_srat_n_q    <= '1;
        s1_bd_q              <= '0;
        s1_illegal_q         <= '0;
        s1_is_push_q         <= '0;
        s1_is_pop_q          <= '0;
        s1_do_swap_q         <= '0;
        s1_is_settag_q       <= '0;
        s1_rel_top_q         <= '0;
        s1_rel_end_q         <= 3'd0;
      end else if (ckpt_restore_i) begin
`ifdef MOSAIC_USTATE_MUTANT_CKPT_CORRUPT
        top_q                <= ckpt_top_q[ckpt_restore_id_i] ^ 3'b001;
        top_swap_n_q         <= ~(ckpt_top_q[ckpt_restore_id_i] ^ 3'b001);
        tag_word_q           <= ckpt_tag_word_q[ckpt_restore_id_i] ^ 16'h0001;
        reg_map_q            <= ckpt_reg_map_q[ckpt_restore_id_i];
        pred_mask_q          <= ckpt_pred_mask_q[ckpt_restore_id_i] ^ 8'hFF;
        pred_cnt_q           <= ckpt_pred_cnt_q[ckpt_restore_id_i] ^ 3'b001;
        pred_cond_q          <= ckpt_pred_cond_q[ckpt_restore_id_i] ^ 4'h1;
        defer_valid_q        <= ~ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_valid_ctrl_n_q <= ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_bd_done_q      <= ~ckpt_defer_bd_done_q[ckpt_restore_id_i];
        s2_pre_def_v_q       <= ~ckpt_defer_valid_q[ckpt_restore_id_i];
        s2_pre_def_bd_q      <= ~ckpt_defer_bd_done_q[ckpt_restore_id_i];
`else
        top_q                <= ckpt_top_q[ckpt_restore_id_i];
        top_swap_n_q         <= ~ckpt_top_q[ckpt_restore_id_i];
        tag_word_q           <= ckpt_tag_word_q[ckpt_restore_id_i];
        reg_map_q            <= ckpt_reg_map_q[ckpt_restore_id_i];
        pred_mask_q          <= ckpt_pred_mask_q[ckpt_restore_id_i];
        pred_cnt_q           <= ckpt_pred_cnt_q[ckpt_restore_id_i];
        pred_cond_q          <= ckpt_pred_cond_q[ckpt_restore_id_i];
        defer_valid_q        <= ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_valid_ctrl_n_q <= ~ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_bd_done_q      <= ckpt_defer_bd_done_q[ckpt_restore_id_i];
        s2_pre_def_v_q       <= ckpt_defer_valid_q[ckpt_restore_id_i];
        s2_pre_def_bd_q      <= ckpt_defer_bd_done_q[ckpt_restore_id_i];
`endif
        s1_valid_q           <= '0;
        s1_valid_srat_n_q    <= '1;
        s1_bd_q              <= '0;
        s1_illegal_q         <= '0;
        s1_is_push_q         <= '0;
        s1_is_pop_q          <= '0;
        s1_do_swap_q         <= '0;
        s1_is_settag_q       <= '0;
        s1_rel_top_q         <= '0;
        s1_rel_end_q         <= 3'd0;
      end else begin
        if (ckpt_save_i) begin
          ckpt_top_q[ckpt_save_id_i]           <= save_top_c;
          ckpt_tag_word_q[ckpt_save_id_i]      <= save_tag_c;
          ckpt_reg_map_q[ckpt_save_id_i]       <= save_map_c;
          ckpt_pred_mask_q[ckpt_save_id_i]     <= save_pmask_c;
          ckpt_pred_cnt_q[ckpt_save_id_i]      <= save_pcnt_c;
          ckpt_pred_cond_q[ckpt_save_id_i]     <= save_pcond_c;
          ckpt_defer_valid_q[ckpt_save_id_i]   <= save_dv_c;
          ckpt_defer_bd_done_q[ckpt_save_id_i] <= save_dbd_c;
        end

        if (advance_i) begin
          // Stage 2 commits s1_*_q
          top_q                <= srat_top_next_c;
          top_swap_n_q         <= ~srat_top_next_c;
          tag_word_q           <= srat_tag_next_c;
          reg_map_q            <= srat_map_next_c;
          pred_mask_q          <= pred_mask_next_c;
          pred_cnt_q           <= pred_cnt_next_c;
          pred_cond_q          <= pred_cond_next_c;

          // Stage 1 captures accepted reordered bundle into s1_*_q
          s1_valid_q           <= s1_v_acc_c;
          s1_valid_srat_n_q    <= ~s1_v_acc_c;
          s1_bd_q              <= s1_bd_c;
          s1_illegal_q         <= s1_illegal_c;
          s1_is_push_q         <= s1_is_push_next_c;
          s1_is_pop_q          <= s1_is_pop_next_c;
          s1_do_swap_q         <= s1_do_swap_next_c;
          s1_is_settag_q       <= s1_is_settag_next_c;
          s1_rel_top_q         <= s1_rel_top_next_c;
          s1_rel_end_q         <= s1_rel_end_next_c;
          s2_pre_def_v_q       <= defer_valid_q;
          s2_pre_def_bd_q      <= defer_bd_done_q;
          defer_valid_q        <= defer_valid_next_c;
          defer_valid_ctrl_n_q <= ~defer_valid_next_c;
          defer_bd_done_q      <= defer_bd_done_next_c;
        end
      end
    end
  end

endmodule : mosaic_chimera_microstate

`default_nettype wire
`endif // MOSAIC_CHIMERA_MICROSTATE_SV_
