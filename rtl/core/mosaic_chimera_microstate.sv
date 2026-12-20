// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Frontend Micro-State Primitives & O(1)
// 4-Slot Checkpoint / Rollback Engine (`rtl/core/mosaic_chimera_microstate.sv`)
// ============================================================================
// Three 100% R01-clean, pack-configured frontend micro-state primitives sharing
// a unified 4-slot O(1) FTQ/ROB checkpoint save/restore and full-flush engine:
//
//   1. Circular Stack-RAT (`top_q[2:0]`, `tag_word_q[15:0]`, `reg_map_q[7:0][2:0]`):
//      - Supports 0-cycle `PUSH`, `POP`, `SWAP(idx)` (stack-top register
//        exchange), and `SET_TAG` chained oldest-first across all 4 decode
//        lanes in 1 cycle, with O(1) checkpoint save/restore and committed
//        architectural rollback on full flush.
//   2. Short-Window Predicate Shift Register (`pred_mask_q[7:0]`,
//      `pred_cnt_q[2:0]`, `pred_cond_q[3:0]`):
//      - Attaches generic 4-bit condition code and 1-bit polarity to the next
//        1..4 decoded instructions in a 4-wide decode bundle, shifting cleanly
//        across 4-wide bundle boundaries, with O(1) checkpoint save/restore.
//   3. Single-Beat Delay-Slot Reorder Controller (`defer_ctrl_q`):
//      - When `has_delay_slot_i == 1'b1`, reorders `{branch, delay_insn}` ->
//        `{delay_insn, branch}` within a 4-wide bundle, tagging `bd_slot_o = 1`
//        and `bd_branch_pc_o = branch_pc` on the delay-slot uop so exceptions
//        report the exact branch PC.
//      - Latches a cross-line pending branch when the branch sits at the last
//        valid lane of a bundle, pairing it with lane 0 of the next bundle
//        with exact consumption backpressure (`consumed_mask_o`) and full O(1)
//        checkpoint / flush rollback.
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

    // Bundle advance & O(1) checkpoint / rollback control
    input  logic                              advance_i,
    input  logic                              flush_i,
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

    // 4-wide decode bundle inputs
    input  logic [LANES-1:0]                  lane_valid_i,

    // Primitive 1: Circular Stack-RAT per-lane commands & lookups
    //   srat_op_i[l]: 0=NOP, 1=PUSH, 2=POP, 3=SWAP(idx), 4=SET_TAG(idx, tag)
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

    // Primitive 2: Short-Window Predicate Shift Register per-lane load & outputs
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
    output logic                              defer_valid_o,
    output logic [PC_W-1:0]                   defer_pc_o,
    output logic [PAYLOAD_W-1:0]              defer_payload_o
);

  // Stack-RAT operation encodings
  localparam logic [2:0] SRAT_NOP     = 3'd0;
  localparam logic [2:0] SRAT_PUSH    = 3'd1;
  localparam logic [2:0] SRAT_POP     = 3'd2;
  localparam logic [2:0] SRAT_SWAP    = 3'd3;
  localparam logic [2:0] SRAT_SET_TAG = 3'd4;

  // Identity register map helper
  function automatic logic [7:0][2:0] id_reg_map();
    logic [7:0][2:0] m;
    for (int i = 0; i < 8; i = i + 1) begin
      m[i] = 3'(i);
    end
    return m;
  endfunction

  // -------------------------------------------------------------------------
  // Active Speculative Micro-State Registers
  // -------------------------------------------------------------------------
  logic [2:0]            top_q;
  logic [15:0]           tag_word_q;
  logic [7:0][2:0]       reg_map_q;

  logic [7:0]            pred_mask_q;
  logic [2:0]            pred_cnt_q;
  logic [3:0]            pred_cond_q;

  logic                  defer_valid_q;
  logic [PC_W-1:0]       defer_pc_q;
  logic [PAYLOAD_W-1:0]  defer_payload_q;

  // Committed architectural Stack-RAT snapshot (for full flush recovery)
  logic [2:0]            cmt_top_q;
  logic [15:0]           cmt_tag_word_q;
  logic [7:0][2:0]       cmt_reg_map_q;

  // 4-slot O(1) checkpoint bank covering all 3 primitives
  logic [NUM_CKPT-1:0][2:0]           ckpt_top_q;
  logic [NUM_CKPT-1:0][15:0]          ckpt_tag_word_q;
  logic [NUM_CKPT-1:0][7:0][2:0]      ckpt_reg_map_q;
  logic [NUM_CKPT-1:0][7:0]           ckpt_pred_mask_q;
  logic [NUM_CKPT-1:0][2:0]           ckpt_pred_cnt_q;
  logic [NUM_CKPT-1:0][3:0]           ckpt_pred_cond_q;
  logic [NUM_CKPT-1:0]                ckpt_defer_valid_q;
  logic [NUM_CKPT-1:0][PC_W-1:0]      ckpt_defer_pc_q;
  logic [NUM_CKPT-1:0][PAYLOAD_W-1:0] ckpt_defer_payload_q;

  assign srat_top_o      = top_q;
  assign srat_tag_word_o = tag_word_q;
  assign srat_reg_map_o  = reg_map_q;
  assign pred_mask_o     = pred_mask_q;
  assign pred_cnt_o      = pred_cnt_q;
  assign pred_cond_o     = pred_cond_q;
  assign defer_valid_o   = defer_valid_q;
  assign defer_pc_o      = defer_pc_q;
  assign defer_payload_o = defer_payload_q;

  // -------------------------------------------------------------------------
  // Primitive 3 (Evaluated First to Compute Exact `consumed_mask_o`)
  // -------------------------------------------------------------------------
  logic [LANES-1:0]                defer_consumed_c;
  logic [LANES-1:0]                defer_out_v_c;
  logic [LANES-1:0][PC_W-1:0]      defer_out_pc_c;
  logic [LANES-1:0][PAYLOAD_W-1:0] defer_out_pay_c;
  logic [LANES-1:0]                defer_out_bd_c;
  logic [LANES-1:0][PC_W-1:0]      defer_out_bpc_c;

  logic [LANES-1:0]                defer_valid_lane_c;
  logic [LANES-1:0][PC_W-1:0]      defer_pc_lane_c;
  logic [LANES-1:0][PAYLOAD_W-1:0] defer_pay_lane_c;
  logic                            defer_valid_next_c;
  logic [PC_W-1:0]                 defer_pc_next_c;
  logic [PAYLOAD_W-1:0]            defer_pay_next_c;

  always_comb begin : comb_delay_slot
    logic                 cur_dv;
    logic [PC_W-1:0]      cur_dpc;
    logic [PAYLOAD_W-1:0] cur_dpay;
    logic [LANE_W:0]      optr;
    logic                 stalled;
    logic [LANE_W-1:0]    slot0;
    logic [LANE_W-1:0]    slot1;

    defer_consumed_c   = '0;
    defer_out_v_c      = '0;
    defer_out_pc_c     = '0;
    defer_out_pay_c    = '0;
    defer_out_bd_c     = '0;
    defer_out_bpc_c    = '0;
    defer_valid_lane_c = '0;
    defer_pc_lane_c    = '0;
    defer_pay_lane_c   = '0;
    defer_valid_next_c = 1'b0;
    defer_pc_next_c    = '0;
    defer_pay_next_c   = '0;

    cur_dv   = has_delay_slot_i ? defer_valid_q : 1'b0;
    cur_dpc  = defer_pc_q;
    cur_dpay = defer_payload_q;
    optr     = '0;
    stalled  = 1'b0;
    slot0    = '0;
    slot1    = '0;

    if (!has_delay_slot_i) begin
      defer_consumed_c = lane_valid_i;
      defer_out_v_c    = lane_valid_i;
      defer_out_pc_c   = in_pc_i;
      defer_out_pay_c  = in_payload_i;
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        defer_valid_lane_c[l] = 1'b0;
        defer_pc_lane_c[l]    = '0;
        defer_pay_lane_c[l]   = '0;
      end
      defer_valid_next_c = 1'b0;
      defer_pc_next_c    = '0;
      defer_pay_next_c   = '0;
    end else begin
      for (int l = 0; l < int'(LANES); l = l + 1) begin
        if (lane_valid_i[l] && !stalled) begin
          if (cur_dv) begin
            // Need 2 output slots for {delay_insn (bd=1), deferred_branch}
            if ((optr + (LANE_W + 1)'(2)) <= (LANE_W + 1)'(LANES)) begin
              slot0                  = optr[LANE_W-1:0];
              slot1                  = optr[LANE_W-1:0] + LANE_W'(1);
              defer_out_v_c[slot0]   = 1'b1;
              defer_out_pc_c[slot0]  = in_pc_i[l];
              defer_out_pay_c[slot0] = in_payload_i[l];
              defer_out_bd_c[slot0]  = 1'b1;
              defer_out_bpc_c[slot0] = cur_dpc;

              defer_out_v_c[slot1]   = 1'b1;
              defer_out_pc_c[slot1]  = cur_dpc;
              defer_out_pay_c[slot1] = cur_dpay;
              defer_out_bd_c[slot1]  = 1'b0;
              defer_out_bpc_c[slot1] = '0;

              optr                = optr + (LANE_W + 1)'(2);
              cur_dv              = 1'b0;
              cur_dpc             = '0;
              cur_dpay            = '0;
              defer_consumed_c[l] = 1'b1;
            end else begin
              stalled = 1'b1;
            end
          end else if (in_is_branch_i[l]) begin
            // Defer branch until its delay-slot instruction arrives
            cur_dv              = 1'b1;
            cur_dpc             = in_pc_i[l];
            cur_dpay            = in_payload_i[l];
            defer_consumed_c[l] = 1'b1;
          end else begin
            // Normal non-branch instruction
            if (optr < (LANE_W + 1)'(LANES)) begin
              slot0                  = optr[LANE_W-1:0];
              defer_out_v_c[slot0]   = 1'b1;
              defer_out_pc_c[slot0]  = in_pc_i[l];
              defer_out_pay_c[slot0] = in_payload_i[l];
              defer_out_bd_c[slot0]  = 1'b0;
              defer_out_bpc_c[slot0] = '0;
              optr                   = optr + (LANE_W + 1)'(1);
              defer_consumed_c[l]    = 1'b1;
            end else begin
              stalled = 1'b1;
            end
          end
        end

        defer_valid_lane_c[l] = cur_dv;
        defer_pc_lane_c[l]    = cur_dpc;
        defer_pay_lane_c[l]   = cur_dpay;
      end

      defer_valid_next_c = cur_dv;
      defer_pc_next_c    = cur_dpc;
      defer_pay_next_c   = cur_dpay;
    end
  end

  assign consumed_mask_o = defer_consumed_c;
  assign out_valid_o     = defer_out_v_c;
  assign out_pc_o        = defer_out_pc_c;
  assign out_payload_o   = defer_out_pay_c;
  assign bd_slot_o       = defer_out_bd_c;
  assign bd_branch_pc_o  = defer_out_bpc_c;

  // -------------------------------------------------------------------------
  // Primitive 1: Circular Stack-RAT 4-Wide Chained Comb Datapath
  // -------------------------------------------------------------------------
  logic [LANES-1:0][2:0]      srat_top_lane_c;
  logic [LANES-1:0][15:0]     srat_tag_lane_c;
  logic [LANES-1:0][7:0][2:0] srat_map_lane_c;
  logic [2:0]                 srat_top_next_c;
  logic [15:0]                srat_tag_next_c;
  logic [7:0][2:0]            srat_map_next_c;

  always_comb begin : comb_stack_rat
    logic [2:0]      cur_top;
    logic [15:0]     cur_tag;
    logic [7:0][2:0] cur_map;
    logic [2:0]      r0_idx;
    logic [2:0]      r1_idx;
    logic [2:0]      push_top;
    logic [2:0]      tgt_idx;
    logic [2:0]      tmp_phys;
    logic [1:0]      tmp_tag;

    cur_top  = top_q;
    cur_tag  = tag_word_q;
    cur_map  = reg_map_q;
    r0_idx   = 3'd0;
    r1_idx   = 3'd0;
    push_top = 3'd0;
    tgt_idx  = 3'd0;
    tmp_phys = 3'd0;
    tmp_tag  = 2'd0;

    srat_src0_phys_o = '0;
    srat_src1_phys_o = '0;
    srat_dst_phys_o  = '0;
    srat_src0_tag_o  = '0;
    srat_top_lane_c  = '0;
    srat_tag_lane_c  = '0;
    srat_map_lane_c  = '0;

    for (int l = 0; l < int'(LANES); l = l + 1) begin
      // Pre-op source lookups (mod-8 wrapping addition)
      r0_idx              = cur_top + srat_src0_idx_i[l];
      r1_idx              = cur_top + srat_src1_idx_i[l];
      srat_src0_phys_o[l] = cur_map[r0_idx];
      srat_src1_phys_o[l] = cur_map[r1_idx];
      srat_src0_tag_o[l]  = cur_tag[{r0_idx, 1'b0} +: 2];

      push_top = cur_top - 3'd1;
      tgt_idx  = cur_top + srat_idx_i[l];

      // Default destination physical register
      srat_dst_phys_o[l] = (srat_op_i[l] == SRAT_PUSH) ? cur_map[push_top] : cur_map[tgt_idx];

      if (defer_consumed_c[l]) begin
        case (srat_op_i[l])
          SRAT_NOP: begin
          end

          SRAT_PUSH: begin
            cur_top                       = push_top;
            cur_tag[{cur_top, 1'b0} +: 2] = srat_tag_i[l];
          end

          SRAT_POP: begin
            cur_tag[{cur_top, 1'b0} +: 2] = 2'b11;
            cur_top                       = cur_top + 3'd1;
          end

          SRAT_SWAP: begin
            tmp_phys                       = cur_map[cur_top];
            cur_map[cur_top]               = cur_map[tgt_idx];
            cur_map[tgt_idx]               = tmp_phys;
            tmp_tag                        = cur_tag[{cur_top, 1'b0} +: 2];
            cur_tag[{cur_top, 1'b0} +: 2]  = cur_tag[{tgt_idx, 1'b0} +: 2];
            cur_tag[{tgt_idx, 1'b0} +: 2]  = tmp_tag;
          end

          SRAT_SET_TAG: begin
            cur_tag[{tgt_idx, 1'b0} +: 2] = srat_tag_i[l];
          end

          default: begin
          end
        endcase
      end

      srat_top_lane_c[l] = cur_top;
      srat_tag_lane_c[l] = cur_tag;
      srat_map_lane_c[l] = cur_map;
    end

    srat_top_next_c = cur_top;
    srat_tag_next_c = cur_tag;
    srat_map_next_c = cur_map;
  end

  // -------------------------------------------------------------------------
  // Primitive 2: Short-Window Predicate Shift Register 4-Wide Comb Datapath
  // -------------------------------------------------------------------------
  logic [LANES-1:0][7:0] pred_mask_lane_c;
  logic [LANES-1:0][2:0] pred_cnt_lane_c;
  logic [LANES-1:0][3:0] pred_cond_lane_c;
  logic [7:0]            pred_mask_next_c;
  logic [2:0]            pred_cnt_next_c;
  logic [3:0]            pred_cond_next_c;

  always_comb begin : comb_pred_shift
    logic [7:0] cur_mask;
    logic [2:0] cur_cnt;
    logic [3:0] cur_cond;

    cur_mask = pred_mask_q;
    cur_cnt  = pred_cnt_q;
    cur_cond = pred_cond_q;

    out_pred_en_o    = '0;
    out_pred_cond_o  = '0;
    out_pred_pol_o   = '0;
    pred_mask_lane_c = '0;
    pred_cnt_lane_c  = '0;
    pred_cond_lane_c = '0;

    for (int l = 0; l < int'(LANES); l = l + 1) begin
      if (defer_consumed_c[l]) begin
        if (pred_load_i[l]) begin
          // Predicate-window opener itself is unpredicated; loads next 1..4 window
          out_pred_en_o[l]   = 1'b0;
          out_pred_cond_o[l] = 4'd0;
          out_pred_pol_o[l]  = 1'b0;
          cur_cnt            = pred_load_cnt_i[l];
          cur_mask           = (pred_load_cnt_i[l] == 3'd0) ? 8'd0 : pred_load_mask_i[l];
          cur_cond           = (pred_load_cnt_i[l] == 3'd0) ? 4'd0 : pred_load_cond_i[l];
        end else if (cur_cnt != 3'd0) begin
          out_pred_en_o[l]   = 1'b1;
          out_pred_cond_o[l] = cur_cond;
          out_pred_pol_o[l]  = cur_mask[0];
          cur_cnt            = cur_cnt - 3'd1;
          cur_mask           = {1'b0, cur_mask[7:1]};
          if (cur_cnt == 3'd0) begin
            cur_cond = 4'd0;
          end
        end
      end

      pred_mask_lane_c[l] = cur_mask;
      pred_cnt_lane_c[l]  = cur_cnt;
      pred_cond_lane_c[l] = cur_cond;
    end

    pred_mask_next_c = cur_mask;
    pred_cnt_next_c  = cur_cnt;
    pred_cond_next_c = cur_cond;
  end

  // -------------------------------------------------------------------------
  // Checkpoint Snapshot Selection (Full-Bundle or Per-Lane)
  // -------------------------------------------------------------------------
  logic [2:0]           save_top_c;
  logic [15:0]          save_tag_c;
  logic [7:0][2:0]      save_map_c;
  logic [7:0]           save_pmask_c;
  logic [2:0]           save_pcnt_c;
  logic [3:0]           save_pcond_c;
  logic                 save_dv_c;
  logic [PC_W-1:0]      save_dpc_c;
  logic [PAYLOAD_W-1:0] save_dpay_c;

  always_comb begin : comb_ckpt_sel
    if (ckpt_save_lane_en_i) begin
      save_top_c   = srat_top_lane_c[ckpt_save_lane_i];
      save_tag_c   = srat_tag_lane_c[ckpt_save_lane_i];
      save_map_c   = srat_map_lane_c[ckpt_save_lane_i];
      save_pmask_c = pred_mask_lane_c[ckpt_save_lane_i];
      save_pcnt_c  = pred_cnt_lane_c[ckpt_save_lane_i];
      save_pcond_c = pred_cond_lane_c[ckpt_save_lane_i];
      save_dv_c    = defer_valid_lane_c[ckpt_save_lane_i];
      save_dpc_c   = defer_pc_lane_c[ckpt_save_lane_i];
      save_dpay_c  = defer_pay_lane_c[ckpt_save_lane_i];
    end else if (advance_i) begin
      save_top_c   = srat_top_next_c;
      save_tag_c   = srat_tag_next_c;
      save_map_c   = srat_map_next_c;
      save_pmask_c = pred_mask_next_c;
      save_pcnt_c  = pred_cnt_next_c;
      save_pcond_c = pred_cond_next_c;
      save_dv_c    = defer_valid_next_c;
      save_dpc_c   = defer_pc_next_c;
      save_dpay_c  = defer_pay_next_c;
    end else begin
      save_top_c   = top_q;
      save_tag_c   = tag_word_q;
      save_map_c   = reg_map_q;
      save_pmask_c = pred_mask_q;
      save_pcnt_c  = pred_cnt_q;
      save_pcond_c = pred_cond_q;
      save_dv_c    = defer_valid_q;
      save_dpc_c   = defer_pc_q;
      save_dpay_c  = defer_payload_q;
    end
  end

  // -------------------------------------------------------------------------
  // Sequential State Update, O(1) 4-Slot Checkpoint Save/Restore, & Flush
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_microstate
    if (!rst_n_i) begin
      top_q           <= 3'd0;
      tag_word_q      <= 16'hFFFF;
      reg_map_q       <= id_reg_map();
      pred_mask_q     <= 8'd0;
      pred_cnt_q      <= 3'd0;
      pred_cond_q     <= 4'd0;
      defer_valid_q   <= 1'b0;
      defer_pc_q      <= '0;
      defer_payload_q <= '0;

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
        ckpt_defer_pc_q[c]      <= '0;
        ckpt_defer_payload_q[c] <= '0;
      end
    end else begin
      // Update committed architectural Stack-RAT snapshot on retire
      if (srat_cmt_we_i) begin
        cmt_top_q      <= srat_cmt_top_i;
        cmt_tag_word_q <= srat_cmt_tag_word_i;
        cmt_reg_map_q  <= srat_cmt_reg_map_i;
      end

      // Strict priority: flush_i > ckpt_restore_i > advance_i
      if (flush_i) begin
        top_q           <= srat_cmt_we_i ? srat_cmt_top_i      : cmt_top_q;
        tag_word_q      <= srat_cmt_we_i ? srat_cmt_tag_word_i : cmt_tag_word_q;
        reg_map_q       <= srat_cmt_we_i ? srat_cmt_reg_map_i  : cmt_reg_map_q;
        pred_mask_q     <= 8'd0;
        pred_cnt_q      <= 3'd0;
        pred_cond_q     <= 4'd0;
        defer_valid_q   <= 1'b0;
        defer_pc_q      <= '0;
        defer_payload_q <= '0;
      end else if (ckpt_restore_i) begin
`ifdef MOSAIC_USTATE_MUTANT_CKPT_CORRUPT
        // NEGATIVE CONTROL: deliberately corrupts restored checkpoint state
        top_q           <= ckpt_top_q[ckpt_restore_id_i] ^ 3'b001;
        tag_word_q      <= ckpt_tag_word_q[ckpt_restore_id_i] ^ 16'h0001;
        reg_map_q       <= ckpt_reg_map_q[ckpt_restore_id_i];
        pred_mask_q     <= ckpt_pred_mask_q[ckpt_restore_id_i] ^ 8'hFF;
        pred_cnt_q      <= ckpt_pred_cnt_q[ckpt_restore_id_i] ^ 3'b001;
        pred_cond_q     <= ckpt_pred_cond_q[ckpt_restore_id_i] ^ 4'h1;
        defer_valid_q   <= ~ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_pc_q      <= ckpt_defer_pc_q[ckpt_restore_id_i] ^ {{(PC_W-1){1'b0}}, 1'b1};
        defer_payload_q <= ckpt_defer_payload_q[ckpt_restore_id_i] ^ {{(PAYLOAD_W-1){1'b0}}, 1'b1};
`else
        top_q           <= ckpt_top_q[ckpt_restore_id_i];
        tag_word_q      <= ckpt_tag_word_q[ckpt_restore_id_i];
        reg_map_q       <= ckpt_reg_map_q[ckpt_restore_id_i];
        pred_mask_q     <= ckpt_pred_mask_q[ckpt_restore_id_i];
        pred_cnt_q      <= ckpt_pred_cnt_q[ckpt_restore_id_i];
        pred_cond_q     <= ckpt_pred_cond_q[ckpt_restore_id_i];
        defer_valid_q   <= ckpt_defer_valid_q[ckpt_restore_id_i];
        defer_pc_q      <= ckpt_defer_pc_q[ckpt_restore_id_i];
        defer_payload_q <= ckpt_defer_payload_q[ckpt_restore_id_i];
`endif
      end else begin
        if (ckpt_save_i) begin
          ckpt_top_q[ckpt_save_id_i]           <= save_top_c;
          ckpt_tag_word_q[ckpt_save_id_i]      <= save_tag_c;
          ckpt_reg_map_q[ckpt_save_id_i]       <= save_map_c;
          ckpt_pred_mask_q[ckpt_save_id_i]     <= save_pmask_c;
          ckpt_pred_cnt_q[ckpt_save_id_i]      <= save_pcnt_c;
          ckpt_pred_cond_q[ckpt_save_id_i]     <= save_pcond_c;
          ckpt_defer_valid_q[ckpt_save_id_i]   <= save_dv_c;
          ckpt_defer_pc_q[ckpt_save_id_i]      <= save_dpc_c;
          ckpt_defer_payload_q[ckpt_save_id_i] <= save_dpay_c;
        end

        if (advance_i) begin
          top_q           <= srat_top_next_c;
          tag_word_q      <= srat_tag_next_c;
          reg_map_q       <= srat_map_next_c;
          pred_mask_q     <= pred_mask_next_c;
          pred_cnt_q      <= pred_cnt_next_c;
          pred_cond_q     <= pred_cond_next_c;
          defer_valid_q   <= defer_valid_next_c;
          defer_pc_q      <= defer_pc_next_c;
          defer_payload_q <= defer_pay_next_c;
        end
      end
    end
  end

endmodule : mosaic_chimera_microstate

`default_nettype wire
`endif // MOSAIC_CHIMERA_MICROSTATE_SV_
