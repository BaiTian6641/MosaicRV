// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_uncomp_baselines.sv
// Reference Baselines for Exact Iso-Interface ICsprout55 9T Synthesis PPA
// Comparison (FF count, um^2 area, delay, leakage):
//   1. `ics55_fair_basepc_fe_iq_ref`: FAIR iso-capacity pre-decode fetch queue
//      storing `1x64b base_pc + 4x3b len + 128b insn + 3b cnt` (~207b/entry)
//      plus a 2-slot raw-PC overflow for rare non-sequential bundles (matching
//      real decoupled fetch-queue microarchitecture instead of storing 4 full
//      64b PCs per sequential bundle, and distinct from post-decode uOp queues
//      like `mosaic_idec_queue`).
//   2. `ics55_uncomp_fe_iq_ref`: Naive uncompressed 32-bundle x 4-wide baseline
//      storing all 4x64b PCs per bundle (`396b`/entry, retained strictly as a
//      historical upper-bound reference).
//   3. `ics55_uncomp_rob_pc_ref`: Uncompressed `128 x 64b` ROB PC + `8 x 64b`
//      branch checkpoint store (`8,704` PC FFs).
// ============================================================================

`ifndef ICS55_UNCOMP_BASELINES_SV_
`define ICS55_UNCOMP_BASELINES_SV_

`default_nettype none

module ics55_uncomp_fe_iq_ref #(
    parameter int unsigned DEPTH = 32,
    parameter int unsigned XLEN  = 64,
    localparam int unsigned PTR_W = $clog2(DEPTH),
    localparam int unsigned OCC_W = $clog2(DEPTH + 1)
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              push_valid_i,
    input  logic [2:0]        push_count_i,
    input  logic [4*XLEN-1:0] push_pc_i,
    input  logic [4*32-1:0]   push_insn_i,
    input  logic [4*3-1:0]    push_len_i,
    output logic              push_ready_o,
    input  logic [2:0]        pop_count_i,
    output logic [3:0]        out_valid_o,
    output logic [4*XLEN-1:0] out_pc_o,
    output logic [4*32-1:0]   out_insn_o,
    output logic [4*3-1:0]    out_len_o,
    input  logic              flush_i,
    input  logic              hold_i,
    output logic [OCC_W-1:0]  bundle_count_o,
    output logic              empty_o,
    output logic              full_o
);
  logic [4*XLEN-1:0] mem_pc_q   [0:DEPTH-1];
  logic [4*32-1:0]   mem_insn_q [0:DEPTH-1];
  logic [11:0]       mem_len_q  [0:DEPTH-1];
  logic [2:0]        mem_cnt_q  [0:DEPTH-1];
  logic [PTR_W-1:0]  head_q, tail_q;
  logic [OCC_W-1:0]  cnt_q;
  logic [1:0]        lane_off_q;

  logic [2:0] rem_lanes, eff_pop;
  logic       do_push, do_pop_b, do_pop_p;

  always_comb begin
    logic [2:0] si;
    si = 3'd0;
    push_ready_o = !hold_i && !flush_i && (cnt_q < OCC_W'(DEPTH));
    do_push      = push_valid_i && (push_count_i != 3'd0) && push_ready_o;
    rem_lanes    = (cnt_q != '0) ? (mem_cnt_q[head_q] - {1'b0, lane_off_q}) : 3'd0;
    eff_pop      = (hold_i || flush_i || (cnt_q == '0)) ? 3'd0 :
                   ((pop_count_i > rem_lanes) ? rem_lanes : pop_count_i);
    do_pop_b     = (eff_pop != 3'd0) && (eff_pop == rem_lanes);
    do_pop_p     = (eff_pop != 3'd0) && (eff_pop < rem_lanes);

    out_valid_o = 4'b0;
    out_pc_o    = '0;
    out_insn_o  = '0;
    out_len_o   = '0;
    if (cnt_q != '0) begin
      for (int k = 0; k < 4; k++) begin
        si = 3'(k) + {1'b0, lane_off_q};
        if (si < mem_cnt_q[head_q]) begin
          out_valid_o[k]           = 1'b1;
          out_pc_o[k*XLEN +: XLEN] = mem_pc_q[head_q][si[1:0]*XLEN +: XLEN];
          out_insn_o[k*32 +: 32]   = mem_insn_q[head_q][si[1:0]*32 +: 32];
          out_len_o[k*3 +: 3]      = mem_len_q[head_q][si[1:0]*3 +: 3];
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i || flush_i) begin
      head_q     <= '0;
      tail_q     <= '0;
      cnt_q      <= '0;
      lane_off_q <= 2'd0;
    end else if (!hold_i) begin
      if (do_push) begin
        mem_pc_q[tail_q]   <= push_pc_i;
        mem_insn_q[tail_q] <= push_insn_i;
        mem_len_q[tail_q]  <= push_len_i;
        mem_cnt_q[tail_q]  <= (push_count_i > 3'd4) ? 3'd4 : push_count_i;
        tail_q             <= tail_q + PTR_W'(1);
      end
      if (do_pop_b) begin
        head_q     <= head_q + PTR_W'(1);
        lane_off_q <= 2'd0;
      end else if (do_pop_p) begin
        lane_off_q <= lane_off_q + eff_pop[1:0];
      end
      cnt_q <= cnt_q + (do_push ? OCC_W'(1) : OCC_W'(0)) - (do_pop_b ? OCC_W'(1) : OCC_W'(0));
    end
  end

  assign bundle_count_o = cnt_q;
  assign empty_o        = (cnt_q == '0);
  assign full_o         = (cnt_q == OCC_W'(DEPTH));
endmodule

// Fair iso-capacity pre-decode fetch queue baseline:
// Stores 1x64b base_pc + 4x3b len + 128b insn + 3b cnt per bundle (rebuilding
// lane 1..3 PCs sequentially from base_pc + lens), with a lossless 2-slot
// raw-PC overflow buffer for arbitrary non-sequential fetch packets.
module ics55_fair_basepc_fe_iq_ref #(
    parameter int unsigned DEPTH        = 32,
    parameter int unsigned RAW_PC_SLOTS = 2,
    parameter int unsigned XLEN         = 64,
    localparam int unsigned PTR_W       = $clog2(DEPTH),
    localparam int unsigned OCC_W       = $clog2(DEPTH + 1),
    localparam int unsigned RPC_W       = (RAW_PC_SLOTS <= 1) ? 1 : $clog2(RAW_PC_SLOTS)
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              push_valid_i,
    input  logic [2:0]        push_count_i,
    input  logic [4*XLEN-1:0] push_pc_i,
    input  logic [4*32-1:0]   push_insn_i,
    input  logic [4*3-1:0]    push_len_i,
    output logic              push_ready_o,
    input  logic [2:0]        pop_count_i,
    output logic [3:0]        out_valid_o,
    output logic [4*XLEN-1:0] out_pc_o,
    output logic [4*32-1:0]   out_insn_o,
    output logic [4*3-1:0]    out_len_o,
    input  logic              flush_i,
    input  logic              hold_i,
    output logic [OCC_W-1:0]  bundle_count_o,
    output logic              empty_o,
    output logic              full_o
);
  logic [XLEN-1:0]         mem_base_pc_q [0:DEPTH-1];
  logic [4*32-1:0]         mem_insn_q    [0:DEPTH-1];
  logic [11:0]             mem_len_q     [0:DEPTH-1];
  logic [2:0]              mem_cnt_q     [0:DEPTH-1];
  logic [DEPTH-1:0]        mem_pc_seq_q;
  logic [RPC_W-1:0]        mem_rpc_idx_q [0:DEPTH-1];

  logic [RAW_PC_SLOTS-1:0] raw_pc_used_q;
  logic [4*XLEN-1:0]       raw_pc_data_q [0:RAW_PC_SLOTS-1];

  logic [PTR_W-1:0]        head_q, tail_q;
  logic [OCC_W-1:0]        cnt_q;
  logic [1:0]              lane_off_q;

  logic [2:0]              push_cnt_clamped;
  logic                    pc_is_seq_c;
  logic                    raw_pc_has_free_c;
  logic [RPC_W-1:0]        raw_pc_free_idx_c;
  logic [2:0]              rem_lanes, eff_pop;
  logic                    do_push, do_pop_b, do_pop_p;

  always_comb begin
    logic [XLEN-1:0]   exp_pc;
    logic [XLEN-1:0]   cur_pc;
    logic [4*XLEN-1:0] dec_pcs;
    logic [2:0]        si;

    exp_pc  = push_pc_i[0 +: XLEN];
    cur_pc  = '0;
    dec_pcs = '0;
    si      = 3'd0;

    push_cnt_clamped = (push_count_i > 3'd4) ? 3'd4 : push_count_i;
    pc_is_seq_c = 1'b1;
    for (int k = 1; k < 4; k++) begin
      exp_pc = exp_pc + {{(XLEN-3){1'b0}}, push_len_i[(k-1)*3 +: 3]};
      if (k < int'(push_cnt_clamped)) begin
        if (push_pc_i[k*XLEN +: XLEN] != exp_pc) begin
          pc_is_seq_c = 1'b0;
        end
      end
    end

    raw_pc_has_free_c = 1'b0;
    raw_pc_free_idx_c = '0;
    for (int r = 0; r < int'(RAW_PC_SLOTS); r++) begin
      if (!raw_pc_has_free_c && !raw_pc_used_q[r]) begin
        raw_pc_has_free_c = 1'b1;
        raw_pc_free_idx_c = RPC_W'(r);
      end
    end

    // Payload-independent backpressure matching mosaic_xor_fe_iq_comp
    push_ready_o = !hold_i && !flush_i && (cnt_q < OCC_W'(DEPTH)) && raw_pc_has_free_c;
    do_push      = push_valid_i && (push_cnt_clamped != 3'd0) && push_ready_o;
    rem_lanes    = (cnt_q != '0) ? (mem_cnt_q[head_q] - {1'b0, lane_off_q}) : 3'd0;
    eff_pop      = (hold_i || flush_i || (cnt_q == '0)) ? 3'd0 :
                   ((pop_count_i > rem_lanes) ? rem_lanes : pop_count_i);
    do_pop_b     = (eff_pop != 3'd0) && (eff_pop == rem_lanes);
    do_pop_p     = (eff_pop != 3'd0) && (eff_pop < rem_lanes);

    dec_pcs = raw_pc_data_q[mem_rpc_idx_q[head_q]];
    if (mem_pc_seq_q[head_q]) begin
      cur_pc = mem_base_pc_q[head_q];
      for (int k = 0; k < 4; k++) begin
        dec_pcs[k*XLEN +: XLEN] = cur_pc;
        cur_pc = cur_pc + {{(XLEN-3){1'b0}}, mem_len_q[head_q][k*3 +: 3]};
      end
    end

    out_valid_o = 4'b0;
    out_pc_o    = '0;
    out_insn_o  = '0;
    out_len_o   = '0;
    if (cnt_q != '0) begin
      for (int k = 0; k < 4; k++) begin
        si = 3'(k) + {1'b0, lane_off_q};
        if (si < mem_cnt_q[head_q]) begin
          out_valid_o[k]           = 1'b1;
          out_pc_o[k*XLEN +: XLEN] = dec_pcs[si[1:0]*XLEN +: XLEN];
          out_insn_o[k*32 +: 32]   = mem_insn_q[head_q][si[1:0]*32 +: 32];
          out_len_o[k*3 +: 3]      = mem_len_q[head_q][si[1:0]*3 +: 3];
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i || flush_i) begin
      head_q        <= '0;
      tail_q        <= '0;
      cnt_q         <= '0;
      lane_off_q    <= 2'd0;
      raw_pc_used_q <= '0;
    end else if (!hold_i) begin
      if (do_pop_b) begin
        head_q     <= head_q + PTR_W'(1);
        lane_off_q <= 2'd0;
        if (!mem_pc_seq_q[head_q]) begin
          raw_pc_used_q[mem_rpc_idx_q[head_q]] <= 1'b0;
        end
      end else if (do_pop_p) begin
        lane_off_q <= lane_off_q + eff_pop[1:0];
      end
      if (do_push) begin
        mem_base_pc_q[tail_q] <= push_pc_i[0 +: XLEN];
        mem_insn_q[tail_q]    <= push_insn_i;
        mem_len_q[tail_q]     <= push_len_i;
        mem_cnt_q[tail_q]     <= push_cnt_clamped;
        mem_pc_seq_q[tail_q]  <= pc_is_seq_c;
        if (!pc_is_seq_c) begin
          mem_rpc_idx_q[tail_q]            <= raw_pc_free_idx_c;
          raw_pc_used_q[raw_pc_free_idx_c] <= 1'b1;
          raw_pc_data_q[raw_pc_free_idx_c] <= push_pc_i;
        end
        tail_q <= tail_q + PTR_W'(1);
      end
      cnt_q <= cnt_q + (do_push ? OCC_W'(1) : OCC_W'(0)) - (do_pop_b ? OCC_W'(1) : OCC_W'(0));
    end
  end

  assign bundle_count_o = cnt_q;
  assign empty_o        = (cnt_q == '0);
  assign full_o         = (cnt_q == OCC_W'(DEPTH)) || !raw_pc_has_free_c;
endmodule

module ics55_uncomp_rob_pc_ref #(
    parameter int unsigned ROB_ENTRIES = 128,
    parameter int unsigned NUM_CKPTS   = 8,
    parameter int unsigned XLEN        = 64,
    localparam int unsigned IDX_W      = $clog2(ROB_ENTRIES),
    localparam int unsigned PTR_W      = IDX_W + 1,
    localparam int unsigned CKPT_W     = $clog2(NUM_CKPTS)
) (
    input  logic                clk_i,
    input  logic                rst_i,
    input  logic                alloc_valid_i,
    input  logic [2:0]          alloc_count_i,
    input  logic [4*XLEN-1:0]   alloc_pc_i,
    output logic                alloc_ready_o,
    input  logic                retire_valid_i,
    input  logic [2:0]          retire_count_i,
    output logic [3:0]          retire_ok_o,
    output logic [4*XLEN-1:0]   retire_pc_o,
    input  logic [IDX_W-1:0]    exc_rd_idx_i,
    output logic                exc_rd_valid_o,
    output logic [XLEN-1:0]     exc_rd_pc_o,
    input  logic                ckpt_alloc_valid_i,
    input  logic [CKPT_W-1:0]   ckpt_alloc_id_i,
    input  logic [XLEN-1:0]     ckpt_alloc_rec_pc_i,
    input  logic                ckpt_free_valid_i,
    input  logic [CKPT_W-1:0]   ckpt_free_id_i,
    input  logic                rollback_valid_i,
    input  logic [CKPT_W-1:0]   rollback_ckpt_id_i,
    output logic                rollback_ok_o,
    output logic [XLEN-1:0]     rollback_rec_pc_o,
    input  logic                flush_i,
    output logic [PTR_W-1:0]    occupancy_o
);
  logic [ROB_ENTRIES-1:0] valid_q;
  logic [XLEN-1:0]        pc_q [0:ROB_ENTRIES-1];
  logic [PTR_W-1:0]       head_q, tail_q;
  logic [NUM_CKPTS-1:0]   ck_v_q;
  logic [PTR_W-1:0]       ck_tl_q [0:NUM_CKPTS-1];
  logic [XLEN-1:0]        ck_pc_q [0:NUM_CKPTS-1];

  logic [PTR_W-1:0] occ_c;
  logic [2:0]       acnt, rcnt, eff_ret;
  logic             do_alloc, do_rb;

  always_comb begin
    logic [IDX_W-1:0] ri;
    ri = '0;
    occ_c         = tail_q - head_q;
    acnt          = (alloc_count_i > 3'd4)  ? 3'd4 : alloc_count_i;
    rcnt          = (retire_count_i > 3'd4) ? 3'd4 : retire_count_i;
    eff_ret       = (!retire_valid_i || flush_i || rollback_valid_i) ? 3'd0 :
                    (({{(PTR_W-3){1'b0}}, rcnt} > occ_c) ? occ_c[2:0] : rcnt);
    alloc_ready_o = !flush_i && !rollback_valid_i &&
                    ((PTR_W'(ROB_ENTRIES) - occ_c) >= {{(PTR_W-3){1'b0}}, acnt});
    do_alloc      = alloc_valid_i && (acnt != 3'd0) && alloc_ready_o;
    do_rb         = rollback_valid_i && !flush_i && ck_v_q[rollback_ckpt_id_i];

    exc_rd_valid_o    = valid_q[exc_rd_idx_i];
    exc_rd_pc_o       = pc_q[exc_rd_idx_i];
    rollback_ok_o     = do_rb;
    rollback_rec_pc_o = ck_pc_q[rollback_ckpt_id_i];

    retire_ok_o = 4'b0;
    retire_pc_o = '0;
    for (int k = 0; k < 4; k++) begin
      ri = head_q[IDX_W-1:0] + IDX_W'(k);
      if (k < int'(eff_ret)) begin
        retire_ok_o[k]              = valid_q[ri];
        retire_pc_o[k*XLEN +: XLEN] = pc_q[ri];
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i || flush_i) begin
      valid_q <= '0;
      head_q  <= '0;
      tail_q  <= '0;
      ck_v_q  <= '0;
    end else if (do_rb) begin
      logic [PTR_W-1:0] rb_occ;
      rb_occ = ck_tl_q[rollback_ckpt_id_i] - head_q;
      tail_q <= ck_tl_q[rollback_ckpt_id_i];
      for (int i = 0; i < int'(ROB_ENTRIES); i++) begin
        logic [IDX_W-1:0] d;
        d = IDX_W'(i) - head_q[IDX_W-1:0];
        valid_q[i] <= valid_q[i] && ({1'b0, d} < rb_occ);
      end
      ck_v_q[rollback_ckpt_id_i] <= 1'b0;
    end else begin
      logic [PTR_W-1:0] nxt_tl;
      for (int k = 0; k < 4; k++) begin
        if (k < int'(eff_ret)) valid_q[head_q[IDX_W-1:0] + IDX_W'(k)] <= 1'b0;
      end
      head_q <= head_q + {{(PTR_W-3){1'b0}}, eff_ret};
      nxt_tl = tail_q;
      if (do_alloc) begin
        for (int k = 0; k < 4; k++) begin
          if (k < int'(acnt)) begin
            logic [IDX_W-1:0] wi;
            wi = tail_q[IDX_W-1:0] + IDX_W'(k);
            valid_q[wi] <= 1'b1;
            pc_q[wi]    <= alloc_pc_i[k*XLEN +: XLEN];
          end
        end
        nxt_tl = tail_q + {{(PTR_W-3){1'b0}}, acnt};
        tail_q <= nxt_tl;
      end
      if (ckpt_free_valid_i) ck_v_q[ckpt_free_id_i] <= 1'b0;
      if (ckpt_alloc_valid_i) begin
        ck_v_q[ckpt_alloc_id_i]  <= 1'b1;
        ck_tl_q[ckpt_alloc_id_i] <= nxt_tl;
        ck_pc_q[ckpt_alloc_id_i] <= ckpt_alloc_rec_pc_i;
      end
    end
  end
  assign occupancy_o = occ_c;
endmodule

`default_nettype wire
`endif
