// SPDX-License-Identifier: Apache-2.0
// MosaicRV — VX-01 + VX-02: Isolated Non-Committing Shadow Window &
// Decoupled Vector Runahead (DVR) Indirect Address-Slice Engine.
//
// Owns a private 32x64-bit shadow register scratch with per-register poison
// bits loaded from an immutable snapshot, a bounded WINDOW_N=32 uop buffer,
// and a LANES=4 spare-lane lease pool with MAX_OUTSTANDING=8 prefetch slots.
//
// Strictly non-committing & isolated:
//   - NEVER writes architectural RAT/PRF/VRF/ROB/CSR (o_arch_wr_en_o == 0)
//   - NEVER emits stores (o_store_req_o == 0)
//   - NEVER injects architectural traps (o_arch_trap_o == 0)
//   - Enforces a strict load-only allowlist (OP_ADD, OP_ADDI, OP_SHL, OP_LOAD_READONLY)
//   - Rejects stores, AMOs, CSRs, MMIO, unknown store dependencies, and
//     branches past slice boundary
//   - Propagates poison across ALU/address ops and blocks any prefetch whose
//     source is poisoned, spec_off_i is high, TLB probe misses/fails perm, or
//     target is MMIO
//   - Preempts immediately on main_demand_reclaim_i, redirect_i, context_chg_i,
//     or spec_off_i, advancing shadow_gen and draining pending credits cleanly.

`default_nettype none
`resetall

module mosaic_shadow_dvr #(
    parameter int unsigned WINDOW_N        = 32,
    parameter int unsigned LANES           = 4,
    parameter int unsigned MAX_OUTSTANDING = 8,
    parameter int unsigned REGS_N          = 32
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // Global isolation & preemption controls
    input  logic                    spec_off_i,
    input  logic                    main_demand_reclaim_i,
    input  logic                    redirect_i,
    input  logic                    context_chg_i,
    input  logic [7:0]              new_context_gen_i,
    input  logic [LANES-1:0]        spare_lane_mask_i,

    // Lease & snapshot acquisition
    input  logic                    lease_req_i,
    input  logic [LANES-1:0]        lease_req_lanes_i,
    input  logic [3:0]              lease_shadow_id_i,
    input  logic [7:0]              lease_context_gen_i,
    /* verilator lint_off UNUSEDSIGNAL */
    // Bit 0 corresponds to x0, which is hardwired zero and never poisoned.
    input  logic [REGS_N-1:0]       lease_init_poison_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Immutable snapshot register initialization port
    input  logic                    snap_wr_valid_i,
    input  logic [4:0]              snap_wr_idx_i,
    input  logic [63:0]             snap_wr_data_i,
    input  logic                    snap_wr_poison_i,

    // Shadow Window push port (non-blocking; drops if !win_ready_o)
    input  logic                    win_push_i,
    output logic                    win_ready_o,
    input  logic [3:0]              win_op_i,
    input  logic [4:0]              win_rd_i,
    input  logic [4:0]              win_rs1_i,
    input  logic [4:0]              win_rs2_i,
    input  logic                    win_use_imm_i,
    input  logic [63:0]             win_imm_i,
    input  logic [1:0]              win_lane_id_i,
    input  logic                    win_unk_store_dep_i,
    input  logic                    win_past_branch_bound_i,

    // Read-only TLB probe & security gate (zero PTW, zero A/D update)
    output logic                    o_probe_valid_o,
    output logic [63:0]             o_probe_va_o,
    input  logic                    tlb_probe_hit_i,
    input  logic                    tlb_perm_ok_i,
    input  logic [63:0]             tlb_probe_pa_i,
    input  logic                    is_mmio_i,

    // IMC read-only prefetch hint interface
    output logic                    pf_req_valid_o,
    input  logic                    pf_req_ready_i,
    output logic [63:0]             pf_req_addr_o,
    output logic [63:0]             pf_req_va_o,
    output logic [3:0]              pf_req_shadow_id_o,
    output logic [7:0]              pf_req_shadow_gen_o,
    output logic [7:0]              pf_req_lease_gen_o,
    output logic [7:0]              pf_req_context_gen_o,
    output logic [1:0]              pf_req_lane_id_o,
    output logic [2:0]              pf_req_slot_id_o,

    // IMC prefetch response interface (updates ONLY private shadow scratch)
    input  logic                    pf_rsp_valid_i,
    input  logic [2:0]              pf_rsp_slot_id_i,
    input  logic [3:0]              pf_rsp_shadow_id_i,
    input  logic [7:0]              pf_rsp_shadow_gen_i,
    input  logic [7:0]              pf_rsp_lease_gen_i,
    input  logic [7:0]              pf_rsp_context_gen_i,
    input  logic [63:0]             pf_rsp_data_i,
    input  logic                    pf_rsp_fault_i,

    // Architectural isolation guarantees (MUST remain 0)
    output logic                    o_arch_wr_en_o,
    output logic                    o_store_req_o,
    output logic                    o_arch_trap_o,

    // Lease & generation observability
    output logic                    lease_grant_o,
    output logic                    lease_drained_o,
    output logic [LANES-1:0]        leased_lanes_o,
    output logic [3:0]              shadow_id_o,
    output logic [7:0]              shadow_gen_o,
    output logic [7:0]              lane_lease_gen_o,
    output logic [7:0]              context_gen_o,

    // Formal & TB observability
    output logic                    o_head_valid_o,
    output logic [3:0]              o_head_op_o,
    output logic                    o_head_src_poison_o,
    output logic                    o_head_blocked_pending_o,
    output logic [5:0]              o_win_count_o,
    output logic [3:0]              o_pending_credits_o,
    output logic [REGS_N-1:0]       o_shadow_poison_vec_o,
    input  logic [4:0]              o_shadow_reg_rd_idx_i,
    output logic [63:0]             o_shadow_reg_rd_val_o,
    output logic                    o_shadow_reg_rd_poison_o,
    output logic [31:0]             o_pf_issued_ctr_o,
    output logic [31:0]             o_poison_blocked_ctr_o,
    output logic [31:0]             o_rejected_op_ctr_o,
    output logic [31:0]             o_stale_drop_ctr_o,
    output logic [31:0]             o_preempt_ctr_o
);

  // Strict load-only allowlist opcodes (must stay inside module)
  localparam logic [3:0] OP_ADD           = 4'd0;
  localparam logic [3:0] OP_ADDI          = 4'd1;
  localparam logic [3:0] OP_SHL           = 4'd2;
  localparam logic [3:0] OP_LOAD_READONLY = 4'd3;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [3:0] OP_STORE         = 4'd4;
  localparam logic [3:0] OP_AMO           = 4'd5;
  localparam logic [3:0] OP_CSR           = 4'd6;
  localparam logic [3:0] OP_BRANCH        = 4'd7;
  /* verilator lint_on UNUSEDPARAM */

  // FSM states
  localparam logic [1:0] ST_IDLE  = 2'd0;
  localparam logic [1:0] ST_RUN   = 2'd1;
  localparam logic [1:0] ST_DRAIN = 2'd2;

  localparam int unsigned WIN_IDX_W  = $clog2(WINDOW_N);
  localparam int unsigned SLOT_IDX_W = $clog2(MAX_OUTSTANDING);

  // FSM & generation metadata
  logic [1:0]             state_q;
  logic                   slice_halted_q;
  logic [LANES-1:0]       leased_lanes_q;
  logic [3:0]             shadow_id_q;
  logic [7:0]             shadow_gen_q;
  logic [7:0]             lease_gen_q;
  logic [7:0]             context_gen_q;

  // Private shadow register scratch (32x64b + poison + pending)
  logic [63:0]            reg_val_q [0:REGS_N-1];
  logic [REGS_N-1:0]      reg_poison_q;
  logic [REGS_N-1:0]      reg_pending_q;

  // Bounded Shadow Window circular FIFO
  logic [3:0]             win_op_q          [0:WINDOW_N-1];
  logic [4:0]             win_rd_q          [0:WINDOW_N-1];
  logic [4:0]             win_rs1_q         [0:WINDOW_N-1];
  logic [4:0]             win_rs2_q         [0:WINDOW_N-1];
  logic                   win_use_imm_q     [0:WINDOW_N-1];
  logic [63:0]            win_imm_q         [0:WINDOW_N-1];
  logic [1:0]             win_lane_q        [0:WINDOW_N-1];
  logic                   win_unk_store_q   [0:WINDOW_N-1];
  logic                   win_past_branch_q [0:WINDOW_N-1];
  logic [WIN_IDX_W-1:0]   win_head_q;
  logic [WIN_IDX_W-1:0]   win_tail_q;
  logic [5:0]             win_count_q;

  // Outstanding prefetch credit & slot ledger
  logic [MAX_OUTSTANDING-1:0] out_valid_q;
  logic [4:0]                 out_rd_q          [0:MAX_OUTSTANDING-1];
  logic [3:0]                 out_shadow_id_q   [0:MAX_OUTSTANDING-1];
  logic [7:0]                 out_shadow_gen_q  [0:MAX_OUTSTANDING-1];
  logic [7:0]                 out_lease_gen_q   [0:MAX_OUTSTANDING-1];
  logic [7:0]                 out_context_gen_q [0:MAX_OUTSTANDING-1];

  // Telemetry counters
  logic [31:0]            pf_issued_ctr_q;
  logic [31:0]            poison_blocked_ctr_q;
  logic [31:0]            rejected_op_ctr_q;
  logic [31:0]            stale_drop_ctr_q;
  logic [31:0]            preempt_ctr_q;

  // Combinational helpers
  logic                   lane_reclaimed_c;
  logic                   preempt_any_c;
  logic [LANES-1:0]       avail_req_lanes_c;
  logic                   head_valid_c;
  logic [3:0]             head_op_c;
  logic [4:0]             head_rd_c;
  logic [4:0]             head_rs1_c;
  logic [4:0]             head_rs2_c;
  logic                   head_use_imm_c;
  logic [63:0]            head_imm_c;
  logic [1:0]             head_lane_c;
  logic                   head_unk_store_c;
  logic                   head_past_branch_c;

  logic                   head_uses_rs1_c;
  logic                   head_uses_rs2_c;
  logic                   head_op_allowed_c;
  logic                   head_lane_leased_c;
  logic                   head_src_poison_c;
  logic                   head_src_pending_c;
  logic                   head_dst_pending_c;
  logic                   head_ready_exec_c;

  logic [63:0]            rs1_val_c;
  logic [63:0]            rs2_val_c;
  logic [63:0]            alu_res_c;
  logic [63:0]            eff_va_c;

  logic [3:0]             pending_credits_c;
  logic                   free_slot_found_c;
  logic [SLOT_IDX_W-1:0]  free_slot_idx_c;

  logic                   rsp_slot_active_c;
  logic                   rsp_tag_matches_c;

  logic                   pf_gate_ok_c;
  logic                   pf_req_fire_c;
  logic                   head_retire_c;
  logic                   head_mark_poison_c;
  logic                   head_halt_slice_c;
  logic                   head_write_alu_c;

  always_comb begin : comb_preempt_and_slots
    lane_reclaimed_c  = (state_q == ST_RUN) && (|(leased_lanes_q & ~spare_lane_mask_i));
    preempt_any_c     = main_demand_reclaim_i || redirect_i || context_chg_i ||
                        spec_off_i || lane_reclaimed_c;
    avail_req_lanes_c = spare_lane_mask_i & lease_req_lanes_i;

    pending_credits_c = 4'd0;
    free_slot_found_c = 1'b0;
    free_slot_idx_c   = {SLOT_IDX_W{1'b0}};
    for (int unsigned s = 0; s < MAX_OUTSTANDING; s = s + 1) begin
      if (out_valid_q[s]) begin
        pending_credits_c = pending_credits_c + 4'd1;
      end else if (!free_slot_found_c) begin
        free_slot_found_c = 1'b1;
        free_slot_idx_c   = s[SLOT_IDX_W-1:0];
      end
    end

    rsp_slot_active_c = pf_rsp_valid_i && out_valid_q[pf_rsp_slot_id_i];
    rsp_tag_matches_c = rsp_slot_active_c &&
                        (state_q == ST_RUN) && !preempt_any_c &&
                        (pf_rsp_shadow_id_i == shadow_id_q) &&
                        (pf_rsp_shadow_gen_i == shadow_gen_q) &&
                        (pf_rsp_lease_gen_i == lease_gen_q) &&
                        (pf_rsp_context_gen_i == context_gen_q) &&
                        (out_shadow_id_q[pf_rsp_slot_id_i] == shadow_id_q) &&
                        (out_shadow_gen_q[pf_rsp_slot_id_i] == shadow_gen_q) &&
                        (out_lease_gen_q[pf_rsp_slot_id_i] == lease_gen_q) &&
                        (out_context_gen_q[pf_rsp_slot_id_i] == context_gen_q);
  end

  always_comb begin : comb_head_eval
    head_valid_c       = (state_q == ST_RUN) && !slice_halted_q && (win_count_q != 6'd0);
    head_op_c          = win_op_q[win_head_q];
    head_rd_c          = win_rd_q[win_head_q];
    head_rs1_c         = win_rs1_q[win_head_q];
    head_rs2_c         = win_rs2_q[win_head_q];
    head_use_imm_c     = win_use_imm_q[win_head_q];
    head_imm_c         = win_imm_q[win_head_q];
    head_lane_c        = win_lane_q[win_head_q];
    head_unk_store_c   = win_unk_store_q[win_head_q];
    head_past_branch_c = win_past_branch_q[win_head_q];

    head_op_allowed_c = (head_op_c == OP_ADD) ||
                        (head_op_c == OP_ADDI) ||
                        (head_op_c == OP_SHL) ||
                        (head_op_c == OP_LOAD_READONLY);

    head_uses_rs1_c = head_op_allowed_c;
    head_uses_rs2_c = (head_op_c == OP_ADD) || ((head_op_c == OP_SHL) && !head_use_imm_c);

    head_lane_leased_c = leased_lanes_q[head_lane_c];

    head_src_poison_c = (head_uses_rs1_c && reg_poison_q[head_rs1_c]) ||
                        (head_uses_rs2_c && reg_poison_q[head_rs2_c]);

    head_src_pending_c = (head_uses_rs1_c && reg_pending_q[head_rs1_c]) ||
                         (head_uses_rs2_c && reg_pending_q[head_rs2_c]);
    head_dst_pending_c = (head_rd_c != 5'd0) && reg_pending_q[head_rd_c];

    head_ready_exec_c = head_valid_c && !preempt_any_c && !head_src_pending_c && !head_dst_pending_c;

    rs1_val_c = (head_rs1_c == 5'd0) ? 64'd0 : reg_val_q[head_rs1_c];
    rs2_val_c = (head_rs2_c == 5'd0) ? 64'd0 : reg_val_q[head_rs2_c];

    eff_va_c  = rs1_val_c + head_imm_c;
    alu_res_c = 64'd0;
    unique case (head_op_c)
      OP_ADD:  alu_res_c = rs1_val_c + rs2_val_c;
      OP_ADDI: alu_res_c = rs1_val_c + head_imm_c;
      OP_SHL:  alu_res_c = rs1_val_c << (head_use_imm_c ? head_imm_c[5:0] : rs2_val_c[5:0]);
      default: alu_res_c = 64'd0;
    endcase

    // Security & prefetch gate
`ifdef MOSAIC_SHADOW_MUTANT_IGNORE_POISON
    pf_gate_ok_c = head_ready_exec_c &&
                   (head_op_c == OP_LOAD_READONLY) &&
                   head_lane_leased_c &&
                   !head_unk_store_c &&
                   !head_past_branch_c &&
                   !spec_off_i &&
                   tlb_probe_hit_i &&
                   tlb_perm_ok_i &&
                   !is_mmio_i &&
                   free_slot_found_c;
`else
    pf_gate_ok_c = head_ready_exec_c &&
                   (head_op_c == OP_LOAD_READONLY) &&
                   head_lane_leased_c &&
                   !head_unk_store_c &&
                   !head_past_branch_c &&
                   !head_src_poison_c &&
                   !spec_off_i &&
                   tlb_probe_hit_i &&
                   tlb_perm_ok_i &&
                   !is_mmio_i &&
                   free_slot_found_c;
`endif

    pf_req_fire_c = pf_gate_ok_c && pf_req_ready_i;

    head_retire_c      = 1'b0;
    head_mark_poison_c = 1'b0;
    head_halt_slice_c  = 1'b0;
    head_write_alu_c   = 1'b0;

    if (head_ready_exec_c) begin
      if (head_past_branch_c) begin
        // Branch past slice boundary halts the shadow slice cleanly
        head_retire_c     = 1'b1;
        head_halt_slice_c = 1'b1;
      end else if (!head_op_allowed_c || !head_lane_leased_c || head_unk_store_c) begin
        // Disallowed op (store/AMO/CSR/etc.), unleased lane, or unknown store dep
        head_retire_c      = 1'b1;
        head_mark_poison_c = 1'b1;
      end else if (head_op_c == OP_LOAD_READONLY) begin
`ifdef MOSAIC_SHADOW_MUTANT_IGNORE_POISON
        if (free_slot_found_c && (!tlb_probe_hit_i || !tlb_perm_ok_i || is_mmio_i)) begin
          head_retire_c      = 1'b1;
          head_mark_poison_c = 1'b1;
        end else if (pf_req_fire_c) begin
          head_retire_c = 1'b1;
        end
`else
        if (head_src_poison_c) begin
          head_retire_c      = 1'b1;
          head_mark_poison_c = 1'b1;
        end else if (free_slot_found_c && (!tlb_probe_hit_i || !tlb_perm_ok_i || is_mmio_i)) begin
          head_retire_c      = 1'b1;
          head_mark_poison_c = 1'b1;
        end else if (pf_req_fire_c) begin
          head_retire_c = 1'b1;
        end
`endif
      end else begin
        // Pure ALU address calculation (OP_ADD, OP_ADDI, OP_SHL)
        head_retire_c = 1'b1;
`ifdef MOSAIC_SHADOW_MUTANT_IGNORE_POISON
        head_write_alu_c = 1'b1;
`else
        if (head_src_poison_c) begin
          head_mark_poison_c = 1'b1;
        end else begin
          head_write_alu_c = 1'b1;
        end
`endif
      end
    end
  end

  // Strict architectural isolation outputs
`ifdef MOSAIC_SHADOW_MUTANT_ARCH_WRITE
  assign o_arch_wr_en_o = head_write_alu_c || (rsp_tag_matches_c && !pf_rsp_fault_i);
`else
  assign o_arch_wr_en_o = 1'b0;
`endif

`ifdef MOSAIC_SHADOW_MUTANT_ALLOW_STORE
  assign o_store_req_o = head_ready_exec_c && (head_op_c == OP_STORE);
`else
  assign o_store_req_o = 1'b0;
`endif

  assign o_arch_trap_o = 1'b0;

  // Read-only TLB probe outputs
  assign o_probe_valid_o = head_ready_exec_c && (head_op_c == OP_LOAD_READONLY) &&
                           !head_past_branch_c && !head_unk_store_c && head_lane_leased_c &&
                           !head_src_poison_c && free_slot_found_c;
  assign o_probe_va_o    = eff_va_c;

  // Prefetch request outputs
  assign pf_req_valid_o       = pf_gate_ok_c;
  assign pf_req_addr_o        = tlb_probe_pa_i;
  assign pf_req_va_o          = eff_va_c;
  assign pf_req_shadow_id_o   = shadow_id_q;
  assign pf_req_shadow_gen_o  = shadow_gen_q;
  assign pf_req_lease_gen_o   = lease_gen_q;
  assign pf_req_context_gen_o = context_gen_q;
  assign pf_req_lane_id_o     = head_lane_c;
  assign pf_req_slot_id_o     = free_slot_idx_c;

  // Window admission & lease status
  assign win_ready_o = (state_q == ST_RUN) && !slice_halted_q && !preempt_any_c &&
                       (win_count_q < 6'(WINDOW_N));
  assign lease_grant_o    = (state_q == ST_RUN);
  assign lease_drained_o  = (state_q == ST_IDLE) && (pending_credits_c == 4'd0);
  assign leased_lanes_o   = leased_lanes_q;
  assign shadow_id_o      = shadow_id_q;
  assign shadow_gen_o     = shadow_gen_q;
  assign lane_lease_gen_o = lease_gen_q;
  assign context_gen_o    = context_gen_q;

  // Observability
  assign o_head_valid_o           = head_valid_c;
  assign o_head_op_o              = head_op_c;
  assign o_head_src_poison_o      = head_src_poison_c;
  assign o_head_blocked_pending_o = head_valid_c && (head_src_pending_c || head_dst_pending_c);
  assign o_win_count_o            = win_count_q;
  assign o_pending_credits_o      = pending_credits_c;
  assign o_shadow_poison_vec_o    = reg_poison_q;
  assign o_shadow_reg_rd_val_o    = (o_shadow_reg_rd_idx_i == 5'd0) ? 64'd0 : reg_val_q[o_shadow_reg_rd_idx_i];
  assign o_shadow_reg_rd_poison_o = (o_shadow_reg_rd_idx_i == 5'd0) ? 1'b0  : reg_poison_q[o_shadow_reg_rd_idx_i];
  assign o_pf_issued_ctr_o        = pf_issued_ctr_q;
  assign o_poison_blocked_ctr_o   = poison_blocked_ctr_q;
  assign o_rejected_op_ctr_o      = rejected_op_ctr_q;
  assign o_stale_drop_ctr_o       = stale_drop_ctr_q;
  assign o_preempt_ctr_o          = preempt_ctr_q;

  // Sequential state machine, private shadow scratch, window, and credit ledger
  always_ff @(posedge clk_i) begin : ff_shadow_dvr
    if (rst_i) begin
      state_q              <= ST_IDLE;
      slice_halted_q       <= 1'b0;
      leased_lanes_q       <= {LANES{1'b0}};
      shadow_id_q          <= 4'd0;
      shadow_gen_q         <= 8'd1;
      lease_gen_q          <= 8'd1;
      context_gen_q        <= 8'd1;
      reg_poison_q         <= {{(REGS_N-1){1'b1}}, 1'b0};
      reg_pending_q        <= {REGS_N{1'b0}};
      for (int unsigned r = 0; r < REGS_N; r = r + 1) begin
        reg_val_q[r] <= 64'd0;
      end
      win_head_q           <= {WIN_IDX_W{1'b0}};
      win_tail_q           <= {WIN_IDX_W{1'b0}};
      win_count_q          <= 6'd0;
      for (int unsigned w = 0; w < WINDOW_N; w = w + 1) begin
        win_op_q[w]          <= 4'd0;
        win_rd_q[w]          <= 5'd0;
        win_rs1_q[w]         <= 5'd0;
        win_rs2_q[w]         <= 5'd0;
        win_use_imm_q[w]     <= 1'b0;
        win_imm_q[w]         <= 64'd0;
        win_lane_q[w]        <= 2'd0;
        win_unk_store_q[w]   <= 1'b0;
        win_past_branch_q[w] <= 1'b0;
      end
      out_valid_q          <= {MAX_OUTSTANDING{1'b0}};
      for (int unsigned s = 0; s < MAX_OUTSTANDING; s = s + 1) begin
        out_rd_q[s]          <= 5'd0;
        out_shadow_id_q[s]   <= 4'd0;
        out_shadow_gen_q[s]  <= 8'd0;
        out_lease_gen_q[s]   <= 8'd0;
        out_context_gen_q[s] <= 8'd0;
      end
      pf_issued_ctr_q      <= 32'd0;
      poison_blocked_ctr_q <= 32'd0;
      rejected_op_ctr_q    <= 32'd0;
      stale_drop_ctr_q     <= 32'd0;
      preempt_ctr_q        <= 32'd0;
    end else begin
      // Context generation tracking
      if (context_chg_i) begin
        context_gen_q <= new_context_gen_i;
      end

      // Response path: frees outstanding slot credit; writes shadow scratch ONLY on exact tag match
      if (rsp_slot_active_c) begin
        out_valid_q[pf_rsp_slot_id_i] <= 1'b0;
        if (rsp_tag_matches_c) begin
          if (out_rd_q[pf_rsp_slot_id_i] != 5'd0) begin
            reg_pending_q[out_rd_q[pf_rsp_slot_id_i]] <= 1'b0;
            if (pf_rsp_fault_i) begin
              reg_poison_q[out_rd_q[pf_rsp_slot_id_i]] <= 1'b1;
            end else begin
              reg_val_q[out_rd_q[pf_rsp_slot_id_i]]    <= pf_rsp_data_i;
              reg_poison_q[out_rd_q[pf_rsp_slot_id_i]] <= 1'b0;
            end
          end
        end else begin
          stale_drop_ctr_q <= stale_drop_ctr_q + 32'd1;
        end
      end

      // State machine & preemption
      unique case (state_q)
        ST_IDLE: begin
          if (lease_req_i && !preempt_any_c && (avail_req_lanes_c != {LANES{1'b0}})) begin
            state_q        <= ST_RUN;
            slice_halted_q <= 1'b0;
            leased_lanes_q <= avail_req_lanes_c;
            shadow_id_q    <= lease_shadow_id_i;
            shadow_gen_q   <= shadow_gen_q + 8'd1;
            lease_gen_q    <= lease_gen_q + 8'd1;
            context_gen_q  <= lease_context_gen_i;
            reg_poison_q   <= {lease_init_poison_i[REGS_N-1:1], 1'b0};
            reg_pending_q  <= {REGS_N{1'b0}};
            win_head_q     <= {WIN_IDX_W{1'b0}};
            win_tail_q     <= {WIN_IDX_W{1'b0}};
            win_count_q    <= 6'd0;
          end
        end

        ST_RUN: begin
          if (preempt_any_c) begin
            // Immediate preemption: stop issue, advance shadow_gen, flush window, drain pending credits
            shadow_gen_q   <= shadow_gen_q + 8'd1;
            win_head_q     <= {WIN_IDX_W{1'b0}};
            win_tail_q     <= {WIN_IDX_W{1'b0}};
            win_count_q    <= 6'd0;
            reg_pending_q  <= {REGS_N{1'b0}};
            slice_halted_q <= 1'b1;
            preempt_ctr_q  <= preempt_ctr_q + 32'd1;

            // Check if all credits already drained (including any response returning this cycle)
            if ((pending_credits_c == 4'd0) ||
                ((pending_credits_c == 4'd1) && rsp_slot_active_c)) begin
              state_q        <= ST_IDLE;
              leased_lanes_q <= {LANES{1'b0}};
            end else begin
              state_q <= ST_DRAIN;
            end
          end else begin
            // Normal window push & head execution
            if (win_push_i && win_ready_o) begin
              win_op_q[win_tail_q]          <= win_op_i;
              win_rd_q[win_tail_q]          <= win_rd_i;
              win_rs1_q[win_tail_q]         <= win_rs1_i;
              win_rs2_q[win_tail_q]         <= win_rs2_i;
              win_use_imm_q[win_tail_q]     <= win_use_imm_i;
              win_imm_q[win_tail_q]         <= win_imm_i;
              win_lane_q[win_tail_q]        <= win_lane_id_i;
              win_unk_store_q[win_tail_q]   <= win_unk_store_dep_i;
              win_past_branch_q[win_tail_q] <= win_past_branch_bound_i;
              win_tail_q                    <= win_tail_q + {{(WIN_IDX_W-1){1'b0}}, 1'b1};
            end

            if (head_retire_c) begin
              win_head_q <= win_head_q + {{(WIN_IDX_W-1){1'b0}}, 1'b1};

              if (head_halt_slice_c) begin
                slice_halted_q    <= 1'b1;
                rejected_op_ctr_q <= rejected_op_ctr_q + 32'd1;
                if (head_rd_c != 5'd0) begin
                  reg_poison_q[head_rd_c] <= 1'b1;
                end
              end else if (head_mark_poison_c) begin
                if (!head_op_allowed_c || !head_lane_leased_c || head_unk_store_c) begin
                  rejected_op_ctr_q <= rejected_op_ctr_q + 32'd1;
                end else begin
                  poison_blocked_ctr_q <= poison_blocked_ctr_q + 32'd1;
                end
                if (head_rd_c != 5'd0) begin
                  reg_poison_q[head_rd_c] <= 1'b1;
                end
              end else if (pf_req_fire_c) begin
                out_valid_q[free_slot_idx_c]       <= 1'b1;
                out_rd_q[free_slot_idx_c]          <= head_rd_c;
                out_shadow_id_q[free_slot_idx_c]   <= shadow_id_q;
                out_shadow_gen_q[free_slot_idx_c]  <= shadow_gen_q;
                out_lease_gen_q[free_slot_idx_c]   <= lease_gen_q;
                out_context_gen_q[free_slot_idx_c] <= context_gen_q;
                pf_issued_ctr_q                    <= pf_issued_ctr_q + 32'd1;
                if (head_rd_c != 5'd0) begin
                  reg_pending_q[head_rd_c] <= 1'b1;
                end
              end else if (head_write_alu_c) begin
                if (head_rd_c != 5'd0) begin
                  reg_val_q[head_rd_c]    <= alu_res_c;
                  reg_poison_q[head_rd_c] <= 1'b0;
                end
              end
            end

            // Update FIFO count
            if ((win_push_i && win_ready_o) && !head_retire_c) begin
              win_count_q <= win_count_q + 6'd1;
            end else if (!(win_push_i && win_ready_o) && head_retire_c) begin
              win_count_q <= win_count_q - 6'd1;
            end
          end
        end

        ST_DRAIN: begin
          // Keep draining until all outstanding credits return
          if ((pending_credits_c == 4'd0) ||
              ((pending_credits_c == 4'd1) && rsp_slot_active_c)) begin
            state_q        <= ST_IDLE;
            leased_lanes_q <= {LANES{1'b0}};
          end
        end

        default: begin
          state_q <= ST_IDLE;
        end
      endcase

      // Snapshot register writes (immutable snapshot load when not draining)
      if (snap_wr_valid_i && (state_q != ST_DRAIN) && !preempt_any_c) begin
        if (snap_wr_idx_i != 5'd0) begin
          reg_val_q[snap_wr_idx_i]     <= snap_wr_data_i;
          reg_poison_q[snap_wr_idx_i]  <= snap_wr_poison_i;
          reg_pending_q[snap_wr_idx_i] <= 1'b0;
        end
      end
    end
  end

endmodule : mosaic_shadow_dvr

`resetall
`default_nettype wire
