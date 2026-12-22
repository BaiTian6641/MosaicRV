// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_pod_legacy_engine -- Archived Legacy Synthetic Dual-Slice Pod Engine
// Extracted verbatim from mosaic_fused_dualcore.sv `g_legacy_pod_engine`
// (`TRUE_POD_EN == 0` legacy compatibility path).
// ============================================================================
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
/* verilator lint_on UNUSEDSIGNAL */
module mosaic_pod_legacy_engine #(
    parameter logic [63:0] CORE0_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CORE1_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter int unsigned BASE_WIDTH     = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    /* verilator lint_off UNUSEDPARAM */
    parameter int unsigned POD_STEER_MODE = 1,
    parameter int unsigned POD_STEER_BIAS = 2,
    /* verilator lint_on UNUSEDPARAM */
    localparam int unsigned POD_W         = (BASE_WIDTH >= 2) ? 2 : 1,
    localparam int unsigned POD_MAX_W     = 2 * POD_W
) (
    input  logic                                c0_dmem_req_ready_i,
    input  logic [64-1:0]                       c0_dmem_rsp_rdata_i,
    input  logic                                c0_dmem_rsp_valid_i,
    input  logic                                c0_imem_req_ready_i,
    input  logic [64-1:0]                       c0_imem_rsp_rdata_i,
    input  logic                                c0_imem_rsp_valid_i,
    input  logic                                c1_dmem_req_ready_i,
    input  logic [64-1:0]                       c1_dmem_rsp_rdata_i,
    input  logic                                c1_dmem_rsp_valid_i,
    input  logic                                c1_imem_req_ready_i,
    input  logic [64-1:0]                       c1_imem_rsp_rdata_i,
    input  logic                                c1_imem_rsp_valid_i,
    input  logic                                clk,
    input  logic                                coh_xbar_en_i,
    input  logic [1:0]                          core_en_i,
    input  logic                                fault_or_irq_i,
    input  logic                                fuse_req_i,
    input  logic                                fusion_active,
    input  logic [2:0]                          fusion_state,
    input  logic                                fusion_trans_hold,
    input  logic [4:0]                          pod_dbg_reg_idx_i,
    input  logic                                pod_exec_en_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]                         pod_l0_bank_conflict_cnt_w,
    /* verilator lint_on UNUSEDSIGNAL */
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]                         pod_l0_dual_bank_hit_cnt_w,
    /* verilator lint_on UNUSEDSIGNAL */
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]                         pod_l0_flash_inv_cnt_w,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                                pod_l0_s0_conflict_w,
    input  logic                                pod_l0_s0_req_hit_w,
    input  logic [63:0]                         pod_l0_s0_rsp_rdata_w,
    input  logic                                pod_l0_s0_rsp_valid_w,
    input  logic                                pod_l0_s1_conflict_w,
    input  logic                                pod_l0_s1_req_hit_w,
    input  logic [63:0]                         pod_l0_s1_rsp_rdata_w,
    input  logic                                pod_l0_s1_rsp_valid_w,
    input  logic                                pod_steer_en_i,
    input  logic                                rst,
    input  logic                                split_req_i,
    input  logic                                sw_coop_ack_i,
    input  logic                                xbar_c0_dmem_req_ready,
    input  logic [63:0]                         xbar_c0_dmem_rsp_rdata,
    input  logic                                xbar_c0_dmem_rsp_valid,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                         xbar_c0_snoop_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                                xbar_c0_snoop_all,
    input  logic                                xbar_c0_snoop_valid,
    input  logic                                xbar_c1_dmem_req_ready,
    input  logic [63:0]                         xbar_c1_dmem_rsp_rdata,
    input  logic                                xbar_c1_dmem_rsp_valid,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                         xbar_c1_snoop_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                                xbar_c1_snoop_all,
    input  logic                                xbar_c1_snoop_valid,
    output logic [63:0]                         pod_c0_dmem_req_addr,
    output logic [2:0]                          pod_c0_dmem_req_size,
    output logic                                pod_c0_dmem_req_valid,
    output logic [63:0]                         pod_c0_dmem_req_wdata,
    output logic                                pod_c0_dmem_req_we,
    output logic [7:0]                          pod_c0_dmem_req_wstrb,
    output logic                                pod_c0_dmem_rsp_ready,
    output logic [63:0]                         pod_c0_imem_req_addr,
    output logic [2:0]                          pod_c0_imem_req_size,
    output logic                                pod_c0_imem_req_valid,
    output logic                                pod_c0_imem_rsp_ready,
    output logic [63:0]                         pod_c1_dmem_req_addr,
    output logic [2:0]                          pod_c1_dmem_req_size,
    output logic                                pod_c1_dmem_req_valid,
    output logic [63:0]                         pod_c1_dmem_req_wdata,
    output logic                                pod_c1_dmem_req_we,
    output logic [7:0]                          pod_c1_dmem_req_wstrb,
    output logic                                pod_c1_dmem_rsp_ready,
    output logic [63:0]                         pod_c1_imem_req_addr,
    output logic [2:0]                          pod_c1_imem_req_size,
    output logic                                pod_c1_imem_req_valid,
    output logic                                pod_c1_imem_rsp_ready,
    output logic [31:0]                         pod_co_steered_cnt_q,
    output logic [5:0]                          pod_ev_cause_c [0:POD_MAX_W-1],
    output logic                                pod_ev_fault_c [0:POD_MAX_W-1],
    output logic [63:0]                         pod_ev_pc_c [0:POD_MAX_W-1],
    output logic [4:0]                          pod_ev_rd_c [0:POD_MAX_W-1],
    output logic [1:0]                          pod_ev_seg_c [0:POD_MAX_W-1],
    output logic [63:0]                         pod_ev_val_c [0:POD_MAX_W-1],
    output logic [POD_MAX_W-1:0]                pod_ev_valid_c,
    output logic [511:0]                        pod_l0_s0_fill_data_c,
    output logic [63:0]                         pod_l0_s0_fill_pa_c,
    output logic                                pod_l0_s0_fill_valid_c,
    output logic [63:0]                         pod_l0_s0_req_pa_c,
    output logic                                pod_l0_s0_req_valid_c,
    output logic [63:0]                         pod_l0_s0_wr_pa_c,
    output logic                                pod_l0_s0_wr_valid_c,
    output logic [511:0]                        pod_l0_s1_fill_data_c,
    output logic [63:0]                         pod_l0_s1_fill_pa_c,
    output logic                                pod_l0_s1_fill_valid_c,
    output logic [63:0]                         pod_l0_s1_req_pa_c,
    output logic                                pod_l0_s1_req_valid_c,
    output logic [63:0]                         pod_l0_s1_wr_pa_c,
    output logic                                pod_l0_s1_wr_valid_c,
    output logic [31:0]                         pod_local_bypass_cnt_q,
    output logic [31:0]                         pod_lsq_fwd_cnt_q,
    output logic [31:0]                         pod_lsq_stall_cnt_q,
    output logic [31:0]                         pod_remote_stall_cnt_q,
    output logic                                pod_s0_busy_c,
    output logic [63:0]                         pod_s0_dbg_reg_w,
    output logic                                pod_s0_halted_q,
    output logic [63:0]                         pod_s0_pc_q,
    output logic [31:0]                         pod_s0_retire_cnt_q,
    output logic                                pod_s1_busy_c,
    output logic [63:0]                         pod_s1_dbg_reg_w,
    output logic                                pod_s1_halted_q,
    output logic [63:0]                         pod_s1_pc_q,
    output logic [31:0]                         pod_s1_retire_cnt_q,
    output logic                                pod_step_remote_c,
    output logic [4:0]                          pod_step_uops_c,
    output logic                                pod_trap_pulse_c
);
  localparam int unsigned POD_FQ_N = 8;
  localparam int unsigned POD_SQ_N = 8;

  // -------------------------------------------------------------------------
  // Pure Combinational RV64IM Decode, ALU, Branch & Byte-Lane Helpers
  // -------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] pod_imm_i(input logic [31:0] insn);
    pod_imm_i = {{52{insn[31]}}, insn[31:20]};
  endfunction

  function automatic logic [63:0] pod_imm_s(input logic [31:0] insn);
    pod_imm_s = {{52{insn[31]}}, insn[31:25], insn[11:7]};
  endfunction

  function automatic logic [63:0] pod_imm_b(input logic [31:0] insn);
    pod_imm_b = {{51{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
  endfunction

  function automatic logic [63:0] pod_imm_u(input logic [31:0] insn);
    pod_imm_u = {{32{insn[31]}}, insn[31:12], 12'd0};
  endfunction

  function automatic logic [63:0] pod_imm_j(input logic [31:0] insn);
    pod_imm_j = {{43{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [7:0] pod_byte_mask(input logic [1:0] sz, input logic [2:0] off);
    case (sz)
      2'd0:    pod_byte_mask = 8'h01 << off;
      2'd1:    pod_byte_mask = 8'h03 << off;
      2'd2:    pod_byte_mask = 8'h0F << off;
      default: pod_byte_mask = 8'hFF;
    endcase
  endfunction

  function automatic logic [63:0] pod_ld_extract(
      input logic [63:0] word64,
      input logic [2:0]  f3,
      input logic [2:0]  off
  );
    logic [63:0] sh_v;
    sh_v = word64 >> {off, 3'b000};
    case (f3)
      3'd0:    pod_ld_extract = {{56{sh_v[7]}},  sh_v[7:0]};    // LB
      3'd1:    pod_ld_extract = {{48{sh_v[15]}}, sh_v[15:0]};   // LH
      3'd2:    pod_ld_extract = {{32{sh_v[31]}}, sh_v[31:0]};   // LW
      3'd3:    pod_ld_extract = sh_v;                           // LD
      3'd4:    pod_ld_extract = {56'd0, sh_v[7:0]};             // LBU
      3'd5:    pod_ld_extract = {48'd0, sh_v[15:0]};            // LHU
      3'd6:    pod_ld_extract = {32'd0, sh_v[31:0]};            // LWU
      default: pod_ld_extract = sh_v;
    endcase
  endfunction

  function automatic logic pod_br_eval(
      input logic [2:0]  f3,
      input logic [63:0] v1,
      input logic [63:0] v2
  );
    case (f3)
      3'd0:    pod_br_eval = (v1 == v2);
      3'd1:    pod_br_eval = (v1 != v2);
      3'd4:    pod_br_eval = ($signed(v1) <  $signed(v2));
      3'd5:    pod_br_eval = ($signed(v1) >= $signed(v2));
      3'd6:    pod_br_eval = (v1 <  v2);
      3'd7:    pod_br_eval = (v1 >= v2);
      default: pod_br_eval = 1'b0;
    endcase
  endfunction

  function automatic logic [63:0] pod_alu_eval(
      input logic [31:0] insn,
      input logic [63:0] pc,
      input logic [63:0] v1,
      input logic [63:0] v2,
      input logic        hart_id
  );
    logic [6:0]  op_v;
    logic [2:0]  f3_v;
    logic [6:0]  f7_v;
    logic [63:0] imm_v;
    logic [31:0] w32_v;
    op_v  = insn[6:0];
    f3_v  = insn[14:12];
    f7_v  = insn[31:25];
    imm_v = pod_imm_i(insn);
    w32_v = 32'd0;
    pod_alu_eval = 64'd0;

    case (op_v)
      7'h37: pod_alu_eval = pod_imm_u(insn);                                  // LUI
      7'h17: pod_alu_eval = pc + pod_imm_u(insn);                             // AUIPC
      7'h6F, 7'h67: pod_alu_eval = pc + 64'd4;                                // JAL / JALR
      7'h13: begin                                                            // OP-IMM
        case (f3_v)
          3'd0: pod_alu_eval = v1 + imm_v;
          3'd2: pod_alu_eval = ($signed(v1) < $signed(imm_v)) ? 64'd1 : 64'd0;
          3'd3: pod_alu_eval = (v1 < imm_v) ? 64'd1 : 64'd0;
          3'd4: pod_alu_eval = v1 ^ imm_v;
          3'd6: pod_alu_eval = v1 | imm_v;
          3'd7: pod_alu_eval = v1 & imm_v;
          3'd1: pod_alu_eval = v1 << insn[25:20];
          3'd5: pod_alu_eval = insn[30] ? ($signed(v1) >>> insn[25:20]) : (v1 >> insn[25:20]);
          default: pod_alu_eval = 64'd0;
        endcase
      end
      7'h1B: begin                                                            // OP-IMM-32
        case (f3_v)
          3'd0: w32_v = v1[31:0] + imm_v[31:0];
          3'd1: w32_v = v1[31:0] << insn[24:20];
          3'd5: w32_v = insn[30] ? ($signed(v1[31:0]) >>> insn[24:20]) : (v1[31:0] >> insn[24:20]);
          default: w32_v = 32'd0;
        endcase
        pod_alu_eval = {{32{w32_v[31]}}, w32_v};
      end
      7'h33: begin                                                            // OP (RV64IM)
        if (f7_v == 7'h01 && f3_v == 3'd0) begin
          pod_alu_eval = v1 * v2;                                             // MUL
        end else begin
          case (f3_v)
            3'd0: pod_alu_eval = insn[30] ? (v1 - v2) : (v1 + v2);
            3'd1: pod_alu_eval = v1 << v2[5:0];
            3'd2: pod_alu_eval = ($signed(v1) < $signed(v2)) ? 64'd1 : 64'd0;
            3'd3: pod_alu_eval = (v1 < v2) ? 64'd1 : 64'd0;
            3'd4: pod_alu_eval = v1 ^ v2;
            3'd5: pod_alu_eval = insn[30] ? ($signed(v1) >>> v2[5:0]) : (v1 >> v2[5:0]);
            3'd6: pod_alu_eval = v1 | v2;
            3'd7: pod_alu_eval = v1 & v2;
            default: pod_alu_eval = 64'd0;
          endcase
        end
      end
      7'h3B: begin                                                            // OP-32
        case (f3_v)
          3'd0: w32_v = insn[30] ? (v1[31:0] - v2[31:0]) : (v1[31:0] + v2[31:0]);
          3'd1: w32_v = v1[31:0] << v2[4:0];
          3'd5: w32_v = insn[30] ? ($signed(v1[31:0]) >>> v2[4:0]) : (v1[31:0] >> v2[4:0]);
          default: w32_v = 32'd0;
        endcase
        pod_alu_eval = {{32{w32_v[31]}}, w32_v};
      end
      7'h73: begin                                                            // CSRRS mhartid
        if (insn[31:20] == 12'hF14) pod_alu_eval = {63'd0, hart_id};
        else                        pod_alu_eval = 64'd0;
      end
      default: pod_alu_eval = 64'd0;
    endcase
  endfunction

  // -------------------------------------------------------------------------
  // Pod Architectural State, Fetch Queues, Steering & Joint LSQ Bridge State
  // -------------------------------------------------------------------------
  typedef enum logic [2:0] {
    POD_LD_IDLE     = 3'd0,
    POD_LD_RETRY    = 3'd1,
    POD_LD_WAIT_L0  = 3'd2,
    POD_LD_REFILL   = 3'd3,
    POD_LD_UNCACHED = 3'd4,
    POD_LD_DONE     = 3'd5
  } pod_ld_st_e;

  typedef enum logic [1:0] {
    POD_DM_IDLE = 2'd0,
    POD_DM_REQ  = 2'd1,
    POD_DM_RSP  = 2'd2
  } pod_dm_st_e;

  // Bulk unreset arrays (clock-only always_ff for Slang [RegisterHasNoReset]!)
  logic [63:0]  pod_s0_rf_q    [0:31];
  logic [63:0]  pod_s1_rf_q    [0:31];
  logic [31:0]  pod_s0_fq_q    [0:POD_FQ_N-1];
  logic [31:0]  pod_s1_fq_q    [0:POD_FQ_N-1];
  logic [63:0]  pod_sq_addr_q  [0:POD_SQ_N-1];
  logic [63:0]  pod_sq_wdata_q [0:POD_SQ_N-1];
  logic [7:0]   pod_sq_wstrb_q [0:POD_SQ_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]   pod_sq_seq_q   [0:POD_SQ_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic         pod_sq_slice_q [0:POD_SQ_N-1];
  logic [511:0] pod_s0_fbuf_q;
  logic [511:0] pod_s1_fbuf_q;

  // Compact resettable architectural & control registers
  logic [31:0]  pod_s0_rf_valid_q, pod_s1_rf_valid_q;
  logic [2:0]   pod_s0_fq_head_q, pod_s0_fq_tail_q;
  logic [3:0]   pod_s0_fq_cnt_q;
  logic [2:0]   pod_s1_fq_head_q, pod_s1_fq_tail_q;
  logic [3:0]   pod_s1_fq_cnt_q;

  logic [63:0]  pod_s0_if_pc_q, pod_s1_if_pc_q;
  logic         pod_s0_if_pend_q, pod_s1_if_pend_q;
  logic         pod_s0_if_kill_q, pod_s1_if_kill_q;
  logic         pod_prev_fused_q;
  logic         pod_prev_trans_q;

  // Producer-Consumer Co-Steering state (`pod_steer_c`)
  logic [31:0]  rd_slice_q;     // Last-writer slice per GPR (0 = Slice 0, 1 = Slice 1)
  logic [31:0]  rd_fresh_q;     // 1-cycle pod-ring freshness (0-cyc local vs 1-cyc peer)
  logic         steer_rr_q;     // Alternating tie-break for independent ops
  logic [7:0]   pod_global_seq_q;

  // Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) control registers
  logic [2:0]   pod_sq_head_q, pod_sq_tail_q;
  logic [3:0]   pod_sq_cnt_q;
  logic         pod_sq_draining_q;
  logic         pod_sq_drain_slice_q;

  // Per-slice Load completion & DMEM refill/drain FSMs
  pod_ld_st_e   pod_ld0_st_q, pod_ld1_st_q;
  logic [63:0]  pod_ld0_addr_q, pod_ld1_addr_q;
  logic [2:0]   pod_ld0_beat_q, pod_ld1_beat_q;
  logic [63:0]  pod_ld0_saved_q, pod_ld1_saved_q;
  logic         pod_ld0_refill_dirty_q, pod_ld1_refill_dirty_q;

  // Frozen bundle snapshot while waiting on 1-2 Tile-L0 / refill loads (prevents
  // newly arriving fetch instructions or rd_fresh_q clearing from mutating an in-flight bundle)
  logic [2:0]           pod_f_hold_n_q;
  logic [POD_MAX_W-1:0] pod_f_hold_slice_q;
  logic [2:0]           pod_f_hold_co_q;
  logic [2:0]           pod_f_hold_lb_q;
  logic [1:0]           pod_s0_hold_n_q, pod_s1_hold_n_q;

  pod_dm_st_e   pod_dm0_st_q, pod_dm1_st_q;
  logic         pod_dm0_for_sq_q, pod_dm1_for_sq_q;
  logic         pod_dm0_we_q, pod_dm1_we_q;
  logic [63:0]  pod_dm0_addr_q, pod_dm1_addr_q;
  logic [7:0]   pod_dm0_wstrb_q, pod_dm1_wstrb_q;
  logic [63:0]  pod_dm0_wdata_q, pod_dm1_wdata_q;

  // Architectural GPR readback (x0 always hardwired 0)
  assign pod_s0_dbg_reg_w = ((pod_dbg_reg_idx_i != 5'd0) && pod_s0_rf_valid_q[pod_dbg_reg_idx_i])
                            ? pod_s0_rf_q[pod_dbg_reg_idx_i] : 64'd0;
  assign pod_s1_dbg_reg_w = ((pod_dbg_reg_idx_i != 5'd0) && pod_s1_rf_valid_q[pod_dbg_reg_idx_i])
                            ? pod_s1_rf_q[pod_dbg_reg_idx_i] : 64'd0;

  // Helper RF readers
  function automatic logic [63:0] pod_rf0_rd(input logic [4:0] r);
    pod_rf0_rd = ((r != 5'd0) && pod_s0_rf_valid_q[r]) ? pod_s0_rf_q[r] : 64'd0;
  endfunction

  function automatic logic [63:0] pod_rf1_rd(input logic [4:0] r);
    pod_rf1_rd = ((r != 5'd0) && pod_s1_rf_valid_q[r]) ? pod_s1_rf_q[r] : 64'd0;
  endfunction

  // Downstream DMEM bus handshakes seen by the Pod engine
  wire        pod_c0_dmem_req_ready_c = coh_xbar_en_i ? xbar_c0_dmem_req_ready : c0_dmem_req_ready_i;
  wire        pod_c0_dmem_rsp_valid_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_valid : c0_dmem_rsp_valid_i;
  wire [63:0] pod_c0_dmem_rsp_rdata_c = coh_xbar_en_i ? xbar_c0_dmem_rsp_rdata : c0_dmem_rsp_rdata_i;
  wire        pod_c1_dmem_req_ready_c = coh_xbar_en_i ? xbar_c1_dmem_req_ready : c1_dmem_req_ready_i;
  wire        pod_c1_dmem_rsp_valid_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_valid : c1_dmem_rsp_valid_i;
  wire [63:0] pod_c1_dmem_rsp_rdata_c = coh_xbar_en_i ? xbar_c1_dmem_rsp_rdata : c1_dmem_rsp_rdata_i;

  // Busy flags exported to u_fusion: guarantees all buffered stores, active
  // memory beats, and in-flight fetches drain before FUSE or SPLIT completes!
  assign pod_s0_busy_c = (pod_sq_cnt_q != 4'd0) || (pod_dm0_st_q != POD_DM_IDLE) || pod_s0_if_pend_q;
  assign pod_s1_busy_c = (pod_sq_cnt_q != 4'd0) || (pod_dm1_st_q != POD_DM_IDLE) || pod_s1_if_pend_q;

  // -------------------------------------------------------------------------
  // Combinational Decode, Producer-Consumer Co-Steering (`pod_steer_c`),
  // Joint Cross-Slice LSQ Disambiguation (`pod_lsq_bridge`) & Commit Plan
  // -------------------------------------------------------------------------
  // Fused-mode evaluated bundle signals (up to POD_MAX_W = 2 or 4 ops/cycle)
  logic [2:0]  f_n_c;
  logic        f_commit_now_c;
  logic        f_hold_start_c;
  logic        f_br_taken_c;
  logic [63:0] f_next_pc_c;
  logic        f_halted_c;
  logic        f_trap_c;
  logic        f_remote_stall_c;
  logic [2:0]  f_co_steer_add_c;
  logic [2:0]  f_local_byp_add_c;
  logic [1:0]  f_lsq_fwd_add_c;
  logic        f_lsq_stall_c;
  logic        f_slice_c       [0:POD_MAX_W-1];
  logic        f_reg_we_c      [0:POD_MAX_W-1];
  logic [4:0]  f_rd_c          [0:POD_MAX_W-1];
  logic [63:0] f_res_c         [0:POD_MAX_W-1];
  logic        f_is_ld_c       [0:POD_MAX_W-1];
  logic        f_is_st_c       [0:POD_MAX_W-1];
  logic [63:0] f_mem_addr_c    [0:POD_MAX_W-1];
  logic [63:0] f_st_wdata_c    [0:POD_MAX_W-1];
  logic [7:0]  f_st_wstrb_c    [0:POD_MAX_W-1];
  logic [2:0]  f_mem_f3_c      [0:POD_MAX_W-1];
  logic        f_ld0_need_c, f_ld1_need_c;
  logic [63:0] f_ld0_addr_c, f_ld1_addr_c;
  logic [1:0]  f_ld0_lane_c, f_ld1_lane_c;

  // Split-mode evaluated bundle signals (Slice 0 & Slice 1 independent, POD_W each)
  logic [1:0]  s0_n_c, s1_n_c;
  logic        s0_commit_now_c, s1_commit_now_c;
  logic        s0_hold_start_c, s1_hold_start_c;
  logic        s0_br_taken_c,   s1_br_taken_c;
  logic [63:0] s0_next_pc_c,    s1_next_pc_c;
  logic        s0_halted_c,     s1_halted_c;
  logic        s0_lsq_fwd_c,    s1_lsq_fwd_c;
  logic        s0_lsq_stall_c,  s1_lsq_stall_c;
  logic        s0_reg_we_c [0:POD_W-1], s1_reg_we_c [0:POD_W-1];
  logic [4:0]  s0_rd_c     [0:POD_W-1], s1_rd_c     [0:POD_W-1];
  logic [63:0] s0_res_c    [0:POD_W-1], s1_res_c    [0:POD_W-1];
  logic        s0_is_ld_c  [0:POD_W-1], s1_is_ld_c  [0:POD_W-1];
  logic        s0_is_st_c  [0:POD_W-1], s1_is_st_c  [0:POD_W-1];
  logic [63:0] s0_maddr_c  [0:POD_W-1], s1_maddr_c  [0:POD_W-1];
  logic [63:0] s0_swdata_c [0:POD_W-1], s1_swdata_c [0:POD_W-1];
  logic [7:0]  s0_swstrb_c [0:POD_W-1], s1_swstrb_c [0:POD_W-1];
  logic [2:0]  s0_mf3_c    [0:POD_W-1], s1_mf3_c    [0:POD_W-1];
  logic        s0_ld_need_c, s1_ld_need_c;
  logic [63:0] s0_ld_addr_c, s1_ld_addr_c;
  logic        s0_ld_lane_c, s1_ld_lane_c;

  // Load slot completion availability on the current cycle
  wire pod_dm0_rsp_fire_c = (pod_dm0_st_q == POD_DM_RSP) && pod_c0_dmem_rsp_valid_c;
  wire pod_dm1_rsp_fire_c = (pod_dm1_st_q == POD_DM_RSP) && pod_c1_dmem_rsp_valid_c;

  wire pod_ld0_snoop_hit_c = (pod_l0_s1_wr_valid_c && (pod_l0_s1_wr_pa_c[63:6] == pod_ld0_addr_q[63:6])) ||
                             (coh_xbar_en_i && xbar_c0_snoop_valid &&
                              (xbar_c0_snoop_all || (xbar_c0_snoop_addr[63:6] == pod_ld0_addr_q[63:6])));
  wire pod_ld1_snoop_hit_c = (pod_l0_s0_wr_valid_c && (pod_l0_s0_wr_pa_c[63:6] == pod_ld1_addr_q[63:6])) ||
                             (coh_xbar_en_i && xbar_c1_snoop_valid &&
                              (xbar_c1_snoop_all || (xbar_c1_snoop_addr[63:6] == pod_ld1_addr_q[63:6])));

  wire pod_ld0_refill_done_c = (pod_ld0_st_q == POD_LD_REFILL) && pod_dm0_rsp_fire_c &&
                               !pod_dm0_for_sq_q && (pod_ld0_beat_q == 3'd7) &&
                               !pod_ld0_refill_dirty_q;
  wire pod_ld1_refill_done_c = (pod_ld1_st_q == POD_LD_REFILL) && pod_dm1_rsp_fire_c &&
                               !pod_dm1_for_sq_q && (pod_ld1_beat_q == 3'd7) &&
                               !pod_ld1_refill_dirty_q;
  wire pod_ld0_unc_done_c    = (pod_ld0_st_q == POD_LD_UNCACHED) && pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q;
  wire pod_ld1_unc_done_c    = (pod_ld1_st_q == POD_LD_UNCACHED) && pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q;

  wire pod_ld0_ready_now_c   = (pod_ld0_st_q == POD_LD_IDLE) || (pod_ld0_st_q == POD_LD_DONE) ||
                               ((pod_ld0_st_q == POD_LD_WAIT_L0) && pod_l0_s0_rsp_valid_w) ||
                               pod_ld0_refill_done_c || pod_ld0_unc_done_c;
  wire pod_ld1_ready_now_c   = (pod_ld1_st_q == POD_LD_IDLE) || (pod_ld1_st_q == POD_LD_DONE) ||
                               ((pod_ld1_st_q == POD_LD_WAIT_L0) && pod_l0_s1_rsp_valid_w) ||
                               pod_ld1_refill_done_c || pod_ld1_unc_done_c;

  // Reconstructed 512b refill lines on beat 7 completion
  logic [511:0] pod_s0_fbuf_next_c, pod_s1_fbuf_next_c;
  always_comb begin : pod_fbuf_comb
    pod_s0_fbuf_next_c = pod_s0_fbuf_q;
    pod_s1_fbuf_next_c = pod_s1_fbuf_q;
    if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q && (pod_ld0_st_q == POD_LD_REFILL)) begin
      pod_s0_fbuf_next_c[{pod_ld0_beat_q, 6'd0} +: 64] = pod_c0_dmem_rsp_rdata_c;
    end
    if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q && (pod_ld1_st_q == POD_LD_REFILL)) begin
      pod_s1_fbuf_next_c[{pod_ld1_beat_q, 6'd0} +: 64] = pod_c1_dmem_rsp_rdata_c;
    end
  end

  // Resolved 64-bit doublewords for held Load Slot 0 & Slot 1
  logic [63:0] pod_ld0_word_c, pod_ld1_word_c;
  always_comb begin : pod_ld_word_comb
    if (pod_ld0_st_q == POD_LD_DONE)          pod_ld0_word_c = pod_ld0_saved_q;
    else if (pod_ld0_st_q == POD_LD_WAIT_L0)  pod_ld0_word_c = pod_l0_s0_rsp_rdata_w;
    else if (pod_ld0_st_q == POD_LD_UNCACHED) pod_ld0_word_c = pod_c0_dmem_rsp_rdata_c;
    else                                      pod_ld0_word_c = pod_s0_fbuf_next_c[{pod_ld0_addr_q[5:3], 6'd0} +: 64];

    if (pod_ld1_st_q == POD_LD_DONE)          pod_ld1_word_c = pod_ld1_saved_q;
    else if (pod_ld1_st_q == POD_LD_WAIT_L0)  pod_ld1_word_c = pod_l0_s1_rsp_rdata_w;
    else if (pod_ld1_st_q == POD_LD_UNCACHED) pod_ld1_word_c = pod_c1_dmem_rsp_rdata_c;
    else                                      pod_ld1_word_c = pod_s1_fbuf_next_c[{pod_ld1_addr_q[5:3], 6'd0} +: 64];
  end

  wire pod_f_holding_c = (pod_ld0_st_q != POD_LD_IDLE) || (pod_ld1_st_q != POD_LD_IDLE);

  // -------------------------------------------------------------------------
  // Fused-Mode (`FS_FUSED_RUN`) Producer-Consumer Co-Steering (`pod_steer_c`)
  // + Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) Evaluation
  // -------------------------------------------------------------------------
  always_comb begin : pod_steer_c
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v;
    logic        is_fence_v, is_trap_v, is_sys_v;
    logic        stop_v;
    logic [31:0] wr_mask_v;
    logic [1:0]  s0_cnt_v, s1_cnt_v;
    logic        s0_mem_v, s1_mem_v;
    logic [2:0]  st_alloc_v;
    logic        f1_v, f2_v, sl1_v, sl2_v, chosen_sl_v;
    logic        co_st_v, loc_byp_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v, part_stl_v, fwd_used_v;
    logic [2:0]  sq_idx_v;

    f_n_c             = 3'd0;
    f_commit_now_c    = 1'b0;
    f_hold_start_c    = 1'b0;
    f_br_taken_c      = 1'b0;
    f_next_pc_c       = pod_s0_pc_q;
    f_halted_c        = 1'b0;
    f_trap_c          = 1'b0;
    f_remote_stall_c  = 1'b0;
    f_co_steer_add_c  = 3'd0;
    f_local_byp_add_c = 3'd0;
    f_lsq_fwd_add_c   = 2'd0;
    f_lsq_stall_c     = 1'b0;
    f_ld0_need_c      = 1'b0;
    f_ld1_need_c      = 1'b0;
    f_ld0_addr_c      = 64'd0;
    f_ld1_addr_c      = 64'd0;
    f_ld0_lane_c      = 2'd0;
    f_ld1_lane_c      = 2'd0;

    for (int unsigned k = 0; k < POD_MAX_W; k++) begin
      f_slice_c[k]    = 1'b0;
      f_reg_we_c[k]   = 1'b0;
      f_rd_c[k]       = 5'd0;
      f_res_c[k]      = 64'd0;
      f_is_ld_c[k]    = 1'b0;
      f_is_st_c[k]    = 1'b0;
      f_mem_addr_c[k] = 64'd0;
      f_st_wdata_c[k] = 64'd0;
      f_st_wstrb_c[k] = 8'd0;
      f_mem_f3_c[k]   = 3'd0;
    end

    stop_v      = 1'b0;
    wr_mask_v   = 32'd0;
    s0_cnt_v    = 2'd0;
    s1_cnt_v    = 2'd0;
    s0_mem_v    = 1'b0;
    s1_mem_v    = 1'b0;
    st_alloc_v  = 3'd0;
    insn_v      = 32'd0;
    pc_v        = 64'd0;
    v1_v        = 64'd0;
    v2_v        = 64'd0;
    ea_v        = 64'd0;
    op_v        = 7'd0;
    rd_v        = 5'd0;
    rs1_v       = 5'd0;
    rs2_v       = 5'd0;
    f3_v        = 3'd0;
    u_rs1_v     = 1'b0;
    u_rs2_v     = 1'b0;
    we_v        = 1'b0;
    is_ld_v     = 1'b0;
    is_st_v     = 1'b0;
    is_br_v     = 1'b0;
    is_jal_v    = 1'b0;
    is_jalr_v   = 1'b0;
    is_fence_v  = 1'b0;
    is_trap_v   = 1'b0;
    is_sys_v    = 1'b0;
    f1_v        = 1'b0;
    f2_v        = 1'b0;
    sl1_v       = 1'b0;
    sl2_v       = 1'b0;
    chosen_sl_v = 1'b0;
    co_st_v     = 1'b0;
    loc_byp_v   = 1'b0;
    ld_m_v      = 8'd0;
    fwd_m_v     = 8'd0;
    fwd_d_v     = 64'd0;
    any_ovl_v   = 1'b0;
    full_fwd_v  = 1'b0;
    part_stl_v  = 1'b0;
    fwd_used_v  = 1'b0;
    sq_idx_v    = 3'd0;

    if (pod_exec_en_i && fusion_active && !pod_s0_halted_q && !fault_or_irq_i && !split_req_i) begin
      for (int unsigned k = 0; k < POD_MAX_W; k++) begin
        if (!stop_v && (4'(k) < pod_s0_fq_cnt_q) &&
            (!pod_f_holding_c || (3'(k) < pod_f_hold_n_q))) begin
          insn_v = pod_s0_fq_q[pod_s0_fq_head_q + 3'(k)];
          pc_v   = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);
          is_trap_v  = is_sys_v && (f3_v == 3'd0);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          // 1. Intra-bundle RAW check (no serial 2xALU chaining inside 1 cycle!)
          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) begin
            stop_v = 1'b1;
          end

          // 2. FENCE / TRAP serialization
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) begin
            stop_v = 1'b1;
          end
          if (!stop_v && is_trap_v && (k > 0)) begin
            stop_v = 1'b1;
          end

          // 3. Producer-Consumer Co-Steering (`pod_steer_c`) & 1-cycle ring check
          if (!stop_v) begin
            v1_v  = pod_rf0_rd(rs1_v);
            v2_v  = pod_rf0_rd(rs2_v);
            ea_v  = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));
            f1_v  = u_rs1_v && (rs1_v != 5'd0) && rd_fresh_q[rs1_v];
            f2_v  = u_rs2_v && (rs2_v != 5'd0) && rd_fresh_q[rs2_v];
            sl1_v = rd_slice_q[rs1_v];
            sl2_v = rd_slice_q[rs2_v];

            chosen_sl_v = 1'b0;
            co_st_v     = 1'b0;
            loc_byp_v   = 1'b0;

            if (pod_f_holding_c) begin
              // Reuse frozen slice assignment latched at hold start
              chosen_sl_v = pod_f_hold_slice_q[k];
            end else if (pod_steer_en_i) begin
              if (f1_v && f2_v && (sl1_v != sl2_v)) begin
                // Genuine cross-slice operand join: pay honest 1-cycle ring penalty
                stop_v = 1'b1;
                if (k == 0) f_remote_stall_c = 1'b1;
              end else if (f1_v || f2_v) begin
                // Co-steer consumer onto producer's slice for 0-cycle local bypass!
                chosen_sl_v = f1_v ? sl1_v : sl2_v;
                if ((!chosen_sl_v && (s0_cnt_v < 2'(POD_W)) && (!(is_ld_v || is_st_v) || !s0_mem_v)) ||
                    ( chosen_sl_v && (s1_cnt_v < 2'(POD_W)) && (!(is_ld_v || is_st_v) || !s1_mem_v))) begin
                  co_st_v   = 1'b1;
                  loc_byp_v = 1'b1;
                end else begin
                  stop_v = 1'b1;
                end
              end else begin
                // Independent op: spread evenly across Slice 0 & Slice 1 (warm tie-break)
                if (is_ld_v || is_st_v) begin
                  if (!s0_mem_v && !s1_mem_v) begin
                    if (s0_cnt_v < s1_cnt_v)      chosen_sl_v = 1'b0;
                    else if (s1_cnt_v < s0_cnt_v) chosen_sl_v = 1'b1;
                    else                          chosen_sl_v = ea_v[6]; // Align to L0 bank!
                  end else if (!s0_mem_v && (s0_cnt_v < 2'(POD_W))) begin
                    chosen_sl_v = 1'b0;
                  end else if (!s1_mem_v && (s1_cnt_v < 2'(POD_W))) begin
                    chosen_sl_v = 1'b1;
                  end else begin
                    stop_v = 1'b1;
                  end
                end else begin
                  if ((s0_cnt_v < 2'(POD_W)) && (s1_cnt_v < 2'(POD_W))) begin
                    if (s0_cnt_v < s1_cnt_v)      chosen_sl_v = 1'b0;
                    else if (s1_cnt_v < s0_cnt_v) chosen_sl_v = 1'b1;
                    else if (u_rs1_v && (rs1_v != 5'd0)) begin
                      chosen_sl_v = sl1_v;
                      co_st_v     = 1'b1;
                    end else begin
                      chosen_sl_v = steer_rr_q ^ k[0];
                    end
                  end else if (s0_cnt_v < 2'(POD_W)) begin
                    chosen_sl_v = 1'b0;
                  end else if (s1_cnt_v < 2'(POD_W)) begin
                    chosen_sl_v = 1'b1;
                  end else begin
                    stop_v = 1'b1;
                  end
                end
              end
            end else begin
              // Ablation mode (`pod_steer_en_i == 0`): naive alternating round-robin
              chosen_sl_v = steer_rr_q ^ k[0];
              if ((chosen_sl_v == 1'b0 && ((s0_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s0_mem_v))) ||
                  (chosen_sl_v == 1'b1 && ((s1_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s1_mem_v)))) begin
                chosen_sl_v = ~chosen_sl_v;
              end
              if ((chosen_sl_v == 1'b0 && ((s0_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s0_mem_v))) ||
                  (chosen_sl_v == 1'b1 && ((s1_cnt_v >= 2'(POD_W)) || ((is_ld_v || is_st_v) && s1_mem_v)))) begin
                stop_v = 1'b1;
              end else if ((f1_v && (sl1_v != chosen_sl_v)) || (f2_v && (sl2_v != chosen_sl_v))) begin
                stop_v = 1'b1;
                if (k == 0) f_remote_stall_c = 1'b1;
              end else if (f1_v || f2_v) begin
                loc_byp_v = 1'b1;
              end
            end

            // 4. Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) check for Loads & Stores
            if (!stop_v && is_st_v && !pod_f_holding_c) begin
              if ((pod_sq_cnt_q + {1'b0, st_alloc_v}) >= 4'(POD_SQ_N)) begin
                stop_v = 1'b1;
                if (k == 0) f_lsq_stall_c = 1'b1;
              end
            end

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            full_fwd_v = 1'b0;
            part_stl_v = 1'b0;
            if (!stop_v && is_ld_v && !pod_f_holding_c) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              // Scan active pod_lsq_bridge store queue oldest -> youngest (BOTH slices!)
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    for (int b = 0; b < 8; b++) begin
                      if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                        fwd_m_v[b]        = 1'b1;
                        fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                      end
                    end
                  end
                end
              end
              // Overlay any older intra-bundle stores (`j < k`) in exact global age order!
              for (int unsigned j = 0; j < POD_MAX_W; j++) begin
                if ((j < k) && f_is_st_c[j] && (f_mem_addr_c[j][63:3] == ea_v[63:3])) begin
                  for (int b = 0; b < 8; b++) begin
                    if (f_st_wstrb_c[j][b]) begin
                      fwd_m_v[b]        = 1'b1;
                      fwd_d_v[b*8 +: 8] = f_st_wdata_c[j][b*8 +: 8];
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              part_stl_v = any_ovl_v && !full_fwd_v;
              if (part_stl_v) begin
                // Partial byte overlap with undrained older peer store: stall cleanly!
                stop_v = 1'b1;
                if (k == 0) f_lsq_stall_c = 1'b1;
              end else if ((full_fwd_v && (f_ld0_need_c || f_ld1_need_c)) ||
                           (!full_fwd_v && fwd_used_v)) begin
                // Keep 0-cycle forwarded loads separate from multi-cycle held L0 loads
                stop_v = 1'b1;
              end
            end

            // 5. Accept instruction `k` into this fused bundle prefix!
            if (!stop_v) begin
              f_slice_c[k]    = chosen_sl_v;
              f_reg_we_c[k]   = we_v;
              f_rd_c[k]       = rd_v;
              f_is_ld_c[k]    = is_ld_v;
              f_is_st_c[k]    = is_st_v;
              f_mem_addr_c[k] = ea_v;
              f_mem_f3_c[k]   = f3_v;
              f_st_wstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              f_st_wdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  f_res_c[k]      = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  f_lsq_fwd_add_c = f_lsq_fwd_add_c + 2'd1;
                  fwd_used_v      = 1'b1;
                end else if (!chosen_sl_v) begin
                  f_ld0_need_c = 1'b1;
                  f_ld0_addr_c = ea_v;
                  f_ld0_lane_c = 2'(k);
                  f_res_c[k]   = pod_ld_extract(pod_ld0_word_c, f3_v, ea_v[2:0]);
                end else begin
                  f_ld1_need_c = 1'b1;
                  f_ld1_addr_c = ea_v;
                  f_ld1_lane_c = 2'(k);
                  f_res_c[k]   = pod_ld_extract(pod_ld1_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                f_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b0);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (!chosen_sl_v) begin
                s0_cnt_v = s0_cnt_v + 2'd1;
                if (is_ld_v || is_st_v) s0_mem_v = 1'b1;
              end else begin
                s1_cnt_v = s1_cnt_v + 2'd1;
                if (is_ld_v || is_st_v) s1_mem_v = 1'b1;
              end
              if (is_st_v) st_alloc_v = st_alloc_v + 3'd1;
              if (co_st_v)   f_co_steer_add_c  = f_co_steer_add_c + 3'd1;
              if (loc_byp_v) f_local_byp_add_c = f_local_byp_add_c + 3'd1;

              f_n_c       = f_n_c + 3'd1;
              f_next_pc_c = pc_v + 64'd4;

              // Control-flow / trap ends this cycle's bundle prefix cleanly
              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  f_br_taken_c = 1'b1;
                  f_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  f_halted_c   = 1'b1;
                  f_next_pc_c  = pc_v;
                end else begin
                  f_br_taken_c = 1'b1;
                  f_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                f_br_taken_c = 1'b1;
                f_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v       = 1'b1;
              end else if (is_trap_v) begin
                f_trap_c    = 1'b1;
                f_next_pc_c = pc_v + 64'd4;
                stop_v      = 1'b1;
              end else if (is_fence_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (f_n_c != 3'd0) begin
        if (!pod_f_holding_c) begin
          if (!f_ld0_need_c && !f_ld1_need_c) f_commit_now_c = 1'b1;
          else                                f_hold_start_c = 1'b1;
        end else if (pod_ld0_ready_now_c && pod_ld1_ready_now_c) begin
          f_commit_now_c = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Split-Mode (`FS_INDEPENDENT`) Independent Slice 0 & Slice 1 Execution
  // -------------------------------------------------------------------------
  always_comb begin : pod_split_s0_comb
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v, is_fence_v, is_sys_v;
    logic        stop_v, mem_used_v, peer_haz_v;
    logic [31:0] wr_mask_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v;
    logic [2:0]  sq_idx_v;

    s0_n_c          = 2'd0;
    s0_commit_now_c = 1'b0;
    s0_hold_start_c = 1'b0;
    s0_br_taken_c   = 1'b0;
    s0_next_pc_c    = pod_s0_pc_q;
    s0_halted_c     = 1'b0;
    s0_lsq_fwd_c    = 1'b0;
    s0_lsq_stall_c  = 1'b0;
    s0_ld_need_c    = 1'b0;
    s0_ld_addr_c    = 64'd0;
    s0_ld_lane_c    = 1'b0;

    for (int unsigned k = 0; k < POD_W; k++) begin
      s0_reg_we_c[k] = 1'b0;
      s0_rd_c[k]     = 5'd0;
      s0_res_c[k]    = 64'd0;
      s0_is_ld_c[k]  = 1'b0;
      s0_is_st_c[k]  = 1'b0;
      s0_maddr_c[k]  = 64'd0;
      s0_swdata_c[k] = 64'd0;
      s0_swstrb_c[k] = 8'd0;
      s0_mf3_c[k]    = 3'd0;
    end

    stop_v     = 1'b0;
    mem_used_v = 1'b0;
    wr_mask_v  = 32'd0;
    insn_v     = 32'd0;
    pc_v       = 64'd0;
    v1_v       = 64'd0;
    v2_v       = 64'd0;
    ea_v       = 64'd0;
    op_v       = 7'd0;
    rd_v       = 5'd0;
    rs1_v      = 5'd0;
    rs2_v      = 5'd0;
    f3_v       = 3'd0;
    u_rs1_v    = 1'b0;
    u_rs2_v    = 1'b0;
    we_v       = 1'b0;
    is_ld_v    = 1'b0;
    is_st_v    = 1'b0;
    is_br_v    = 1'b0;
    is_jal_v   = 1'b0;
    is_jalr_v  = 1'b0;
    is_fence_v = 1'b0;
    is_sys_v   = 1'b0;
    peer_haz_v = 1'b0;
    ld_m_v     = 8'd0;
    fwd_m_v    = 8'd0;
    fwd_d_v    = 64'd0;
    any_ovl_v  = 1'b0;
    full_fwd_v = 1'b0;
    sq_idx_v   = 3'd0;

    if (pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[0] &&
        !pod_s0_halted_q && !(fuse_req_i && sw_coop_ack_i)) begin
      for (int unsigned k = 0; k < POD_W; k++) begin
        if (!stop_v && (4'(k) < pod_s0_fq_cnt_q) &&
            ((pod_ld0_st_q == POD_LD_IDLE) || (2'(k) < pod_s0_hold_n_q))) begin
          insn_v = pod_s0_fq_q[pod_s0_fq_head_q + 3'(k)];
          pc_v   = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) stop_v = 1'b1;
          if (!stop_v && (is_ld_v || is_st_v) && mem_used_v)    stop_v = 1'b1;
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) stop_v = 1'b1;
          if (!stop_v && is_st_v && (pod_sq_cnt_q >= 4'(POD_SQ_N - 1))) begin
            stop_v = 1'b1;
            if (k == 0) s0_lsq_stall_c = 1'b1;
          end

          if (!stop_v) begin
            v1_v = pod_rf0_rd(rs1_v);
            v2_v = pod_rf0_rd(rs2_v);
            ea_v = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            peer_haz_v = 1'b0;
            full_fwd_v = 1'b0;
            if (is_ld_v && (pod_ld0_st_q == POD_LD_IDLE)) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    if (pod_sq_slice_q[sq_idx_v] == 1'b0) begin
                      for (int b = 0; b < 8; b++) begin
                        if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                          fwd_m_v[b]        = 1'b1;
                          fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                        end
                      end
                    end else begin
                      // Peer slice store still draining: stall for strict SWMR!
                      peer_haz_v = 1'b1;
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = !peer_haz_v && any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              if (peer_haz_v || (any_ovl_v && !full_fwd_v)) begin
                stop_v = 1'b1;
                if (k == 0) s0_lsq_stall_c = 1'b1;
              end
            end

            if (!stop_v) begin
              s0_reg_we_c[k] = we_v;
              s0_rd_c[k]     = rd_v;
              s0_is_ld_c[k]  = is_ld_v;
              s0_is_st_c[k]  = is_st_v;
              s0_maddr_c[k]  = ea_v;
              s0_mf3_c[k]    = f3_v;
              s0_swstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              s0_swdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  s0_res_c[k]  = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  s0_lsq_fwd_c = 1'b1;
                end else begin
                  s0_ld_need_c = 1'b1;
                  s0_ld_addr_c = ea_v;
                  s0_ld_lane_c = k[0];
                  s0_res_c[k]  = pod_ld_extract(pod_ld0_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                s0_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b0);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (is_ld_v || is_st_v) mem_used_v = 1'b1;
              s0_n_c       = s0_n_c + 2'd1;
              s0_next_pc_c = pc_v + 64'd4;

              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  s0_br_taken_c = 1'b1;
                  s0_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  s0_halted_c  = 1'b1;
                  s0_next_pc_c = pc_v;
                end else begin
                  s0_br_taken_c = 1'b1;
                  s0_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                s0_br_taken_c = 1'b1;
                s0_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v        = 1'b1;
              end else if (is_fence_v || is_sys_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (s0_n_c != 2'd0) begin
        if (pod_ld0_st_q == POD_LD_IDLE) begin
          if (!s0_ld_need_c) s0_commit_now_c = 1'b1;
          else               s0_hold_start_c = 1'b1;
        end else if (pod_ld0_ready_now_c) begin
          s0_commit_now_c = 1'b1;
        end
      end
    end
  end

  always_comb begin : pod_split_s1_comb
    logic [31:0] insn_v;
    logic [63:0] pc_v, v1_v, v2_v, ea_v;
    logic [6:0]  op_v;
    logic [4:0]  rd_v, rs1_v, rs2_v;
    logic [2:0]  f3_v;
    logic        u_rs1_v, u_rs2_v, we_v, is_ld_v, is_st_v, is_br_v, is_jal_v, is_jalr_v, is_fence_v, is_sys_v;
    logic        stop_v, mem_used_v, peer_haz_v;
    logic [31:0] wr_mask_v;
    logic [7:0]  ld_m_v, fwd_m_v;
    logic [63:0] fwd_d_v;
    logic        any_ovl_v, full_fwd_v;
    logic [2:0]  sq_idx_v;

    s1_n_c          = 2'd0;
    s1_commit_now_c = 1'b0;
    s1_hold_start_c = 1'b0;
    s1_br_taken_c   = 1'b0;
    s1_next_pc_c    = pod_s1_pc_q;
    s1_halted_c     = 1'b0;
    s1_lsq_fwd_c    = 1'b0;
    s1_lsq_stall_c  = 1'b0;
    s1_ld_need_c    = 1'b0;
    s1_ld_addr_c    = 64'd0;
    s1_ld_lane_c    = 1'b0;

    for (int unsigned k = 0; k < POD_W; k++) begin
      s1_reg_we_c[k] = 1'b0;
      s1_rd_c[k]     = 5'd0;
      s1_res_c[k]    = 64'd0;
      s1_is_ld_c[k]  = 1'b0;
      s1_is_st_c[k]  = 1'b0;
      s1_maddr_c[k]  = 64'd0;
      s1_swdata_c[k] = 64'd0;
      s1_swstrb_c[k] = 8'd0;
      s1_mf3_c[k]    = 3'd0;
    end

    stop_v     = 1'b0;
    mem_used_v = 1'b0;
    wr_mask_v  = 32'd0;
    insn_v     = 32'd0;
    pc_v       = 64'd0;
    v1_v       = 64'd0;
    v2_v       = 64'd0;
    ea_v       = 64'd0;
    op_v       = 7'd0;
    rd_v       = 5'd0;
    rs1_v      = 5'd0;
    rs2_v      = 5'd0;
    f3_v       = 3'd0;
    u_rs1_v    = 1'b0;
    u_rs2_v    = 1'b0;
    we_v       = 1'b0;
    is_ld_v    = 1'b0;
    is_st_v    = 1'b0;
    is_br_v    = 1'b0;
    is_jal_v   = 1'b0;
    is_jalr_v  = 1'b0;
    is_fence_v = 1'b0;
    is_sys_v   = 1'b0;
    peer_haz_v = 1'b0;
    ld_m_v     = 8'd0;
    fwd_m_v    = 8'd0;
    fwd_d_v    = 64'd0;
    any_ovl_v  = 1'b0;
    full_fwd_v = 1'b0;
    sq_idx_v   = 3'd0;

    if (pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[1] &&
        !pod_s1_halted_q && !(fuse_req_i && sw_coop_ack_i)) begin
      for (int unsigned k = 0; k < POD_W; k++) begin
        if (!stop_v && (4'(k) < pod_s1_fq_cnt_q) &&
            ((pod_ld1_st_q == POD_LD_IDLE) || (2'(k) < pod_s1_hold_n_q))) begin
          insn_v = pod_s1_fq_q[pod_s1_fq_head_q + 3'(k)];
          pc_v   = pod_s1_pc_q + {59'd0, 3'(k), 2'b00};
          op_v   = insn_v[6:0];
          rd_v   = insn_v[11:7];
          f3_v   = insn_v[14:12];
          rs1_v  = insn_v[19:15];
          rs2_v  = insn_v[24:20];

          is_ld_v    = (op_v == 7'h03);
          is_st_v    = (op_v == 7'h23);
          is_br_v    = (op_v == 7'h63);
          is_jal_v   = (op_v == 7'h6F);
          is_jalr_v  = (op_v == 7'h67);
          is_fence_v = (op_v == 7'h0F);
          is_sys_v   = (op_v == 7'h73);

          u_rs1_v = (op_v == 7'h13) || (op_v == 7'h1B) || (op_v == 7'h33) ||
                    (op_v == 7'h3B) || is_ld_v || is_st_v || is_br_v || is_jalr_v;
          u_rs2_v = (op_v == 7'h33) || (op_v == 7'h3B) || is_st_v || is_br_v;
          we_v    = ((op_v == 7'h37) || (op_v == 7'h17) || (op_v == 7'h13) ||
                     (op_v == 7'h1B) || (op_v == 7'h33) || (op_v == 7'h3B) ||
                     is_ld_v || is_jal_v || is_jalr_v || (is_sys_v && f3_v != 3'd0)) &&
                    (rd_v != 5'd0);

          if ((u_rs1_v && (rs1_v != 5'd0) && wr_mask_v[rs1_v]) ||
              (u_rs2_v && (rs2_v != 5'd0) && wr_mask_v[rs2_v])) stop_v = 1'b1;
          if (!stop_v && (is_ld_v || is_st_v) && mem_used_v)    stop_v = 1'b1;
          if (!stop_v && is_fence_v && ((k > 0) || (pod_sq_cnt_q != 4'd0))) stop_v = 1'b1;
          if (!stop_v && is_st_v && (pod_sq_cnt_q >= 4'(POD_SQ_N - 2))) begin
            stop_v = 1'b1;
            if (k == 0) s1_lsq_stall_c = 1'b1;
          end

          if (!stop_v) begin
            v1_v = pod_rf1_rd(rs1_v);
            v2_v = pod_rf1_rd(rs2_v);
            ea_v = v1_v + (is_st_v ? pod_imm_s(insn_v) : pod_imm_i(insn_v));

            fwd_m_v    = 8'h00;
            fwd_d_v    = 64'd0;
            peer_haz_v = 1'b0;
            full_fwd_v = 1'b0;
            if (is_ld_v && (pod_ld1_st_q == POD_LD_IDLE)) begin
              ld_m_v = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              for (int unsigned si = 0; si < POD_SQ_N; si++) begin
                if (4'(si) < pod_sq_cnt_q) begin
                  sq_idx_v = pod_sq_head_q + 3'(si);
                  if (pod_sq_addr_q[sq_idx_v][63:3] == ea_v[63:3]) begin
                    if (pod_sq_slice_q[sq_idx_v] == 1'b1) begin
                      for (int b = 0; b < 8; b++) begin
                        if (pod_sq_wstrb_q[sq_idx_v][b]) begin
                          fwd_m_v[b]        = 1'b1;
                          fwd_d_v[b*8 +: 8] = pod_sq_wdata_q[sq_idx_v][b*8 +: 8];
                        end
                      end
                    end else begin
                      peer_haz_v = 1'b1;
                    end
                  end
                end
              end
              any_ovl_v  = ((ld_m_v & fwd_m_v) != 8'h00);
              full_fwd_v = !peer_haz_v && any_ovl_v && ((ld_m_v & ~fwd_m_v) == 8'h00);
              if (peer_haz_v || (any_ovl_v && !full_fwd_v)) begin
                stop_v = 1'b1;
                if (k == 0) s1_lsq_stall_c = 1'b1;
              end
            end

            if (!stop_v) begin
              s1_reg_we_c[k] = we_v;
              s1_rd_c[k]     = rd_v;
              s1_is_ld_c[k]  = is_ld_v;
              s1_is_st_c[k]  = is_st_v;
              s1_maddr_c[k]  = ea_v;
              s1_mf3_c[k]    = f3_v;
              s1_swstrb_c[k] = pod_byte_mask(f3_v[1:0], ea_v[2:0]);
              s1_swdata_c[k] = v2_v << {ea_v[2:0], 3'b000};

              if (is_ld_v) begin
                if (full_fwd_v) begin
                  s1_res_c[k]  = pod_ld_extract(fwd_d_v, f3_v, ea_v[2:0]);
                  s1_lsq_fwd_c = 1'b1;
                end else begin
                  s1_ld_need_c = 1'b1;
                  s1_ld_addr_c = ea_v;
                  s1_ld_lane_c = k[0];
                  s1_res_c[k]  = pod_ld_extract(pod_ld1_word_c, f3_v, ea_v[2:0]);
                end
              end else begin
                s1_res_c[k] = pod_alu_eval(insn_v, pc_v, v1_v, v2_v, 1'b1);
              end

              if (we_v) wr_mask_v[rd_v] = 1'b1;
              if (is_ld_v || is_st_v) mem_used_v = 1'b1;
              s1_n_c       = s1_n_c + 2'd1;
              s1_next_pc_c = pc_v + 64'd4;

              if (is_br_v) begin
                if (pod_br_eval(f3_v, v1_v, v2_v)) begin
                  s1_br_taken_c = 1'b1;
                  s1_next_pc_c  = pc_v + pod_imm_b(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jal_v) begin
                if (insn_v == 32'h0000_006F) begin
                  s1_halted_c  = 1'b1;
                  s1_next_pc_c = pc_v;
                end else begin
                  s1_br_taken_c = 1'b1;
                  s1_next_pc_c  = pc_v + pod_imm_j(insn_v);
                end
                stop_v = 1'b1;
              end else if (is_jalr_v) begin
                s1_br_taken_c = 1'b1;
                s1_next_pc_c  = (v1_v + pod_imm_i(insn_v)) & ~64'd1;
                stop_v        = 1'b1;
              end else if (is_fence_v || is_sys_v) begin
                stop_v = 1'b1;
              end
            end
          end
        end
      end

      if (s1_n_c != 2'd0) begin
        if (pod_ld1_st_q == POD_LD_IDLE) begin
          if (!s1_ld_need_c) s1_commit_now_c = 1'b1;
          else               s1_hold_start_c = 1'b1;
        end else if (pod_ld1_ready_now_c) begin
          s1_commit_now_c = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Tile-L0 Lookup, Refill Install, Store Coherence & DROB Event Wiring
  // -------------------------------------------------------------------------
  wire pod_f_ld0_probe_c = f_hold_start_c && f_ld0_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld0_addr_c);
  wire pod_f_ld1_probe_c = f_hold_start_c && f_ld1_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld1_addr_c);
  wire pod_s_ld0_probe_c = s0_hold_start_c && s0_ld_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(s0_ld_addr_c);
  wire pod_s_ld1_probe_c = s1_hold_start_c && s1_ld_need_c && mosaic_cfg_pkg::mosaic_pa_cacheable(s1_ld_addr_c);

  logic        pod_l0_s0_wr_next_c, pod_l0_s1_wr_next_c;
  logic [63:0] pod_l0_s0_wr_pa_next_c, pod_l0_s1_wr_pa_next_c;
  logic        pod_l0_s0_wr_q, pod_l0_s1_wr_q;
  logic [63:0] pod_l0_s0_wr_pa_q, pod_l0_s1_wr_pa_q;

  always_comb begin : pod_l0_io_comb
    pod_l0_s0_req_valid_c  = 1'b0;
    pod_l0_s0_req_pa_c     = 64'd0;
    pod_l0_s1_req_valid_c  = 1'b0;
    pod_l0_s1_req_pa_c     = 64'd0;
    pod_l0_s0_fill_valid_c = pod_ld0_refill_done_c;
    pod_l0_s0_fill_pa_c    = {pod_ld0_addr_q[63:6], 6'd0};
    pod_l0_s0_fill_data_c  = pod_s0_fbuf_next_c;
    pod_l0_s1_fill_valid_c = pod_ld1_refill_done_c;
    pod_l0_s1_fill_pa_c    = {pod_ld1_addr_q[63:6], 6'd0};
    pod_l0_s1_fill_data_c  = pod_s1_fbuf_next_c;
    pod_l0_s0_wr_next_c    = 1'b0;
    pod_l0_s0_wr_pa_next_c = 64'd0;
    pod_l0_s1_wr_next_c    = 1'b0;
    pod_l0_s1_wr_pa_next_c = 64'd0;

    // Lookup probes (fresh hold start OR post-bank-conflict retry)
    if (fusion_active) begin
      if (pod_ld0_st_q == POD_LD_RETRY) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = pod_ld0_addr_q;
      end else if (pod_f_ld0_probe_c) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = f_ld0_addr_c;
      end
      if (pod_ld1_st_q == POD_LD_RETRY) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = pod_ld1_addr_q;
      end else if (pod_f_ld1_probe_c) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = f_ld1_addr_c;
      end
      // Store invalidations on atomic bundle commit (registered 1 cycle so an
      // older load in the same bundle never races a younger store and zero
      // combinational loop exists with mosaic_tile_l0_pod_coh.s{0,1}_rsp_inv_c)
      if (f_commit_now_c) begin
        for (int unsigned k = 0; k < POD_MAX_W; k++) begin
          if ((3'(k) < f_n_c) && f_is_st_c[k]) begin
            if (!f_slice_c[k]) begin
              pod_l0_s0_wr_next_c    = 1'b1;
              pod_l0_s0_wr_pa_next_c = f_mem_addr_c[k];
            end else begin
              pod_l0_s1_wr_next_c    = 1'b1;
              pod_l0_s1_wr_pa_next_c = f_mem_addr_c[k];
            end
          end
        end
      end
    end else if (fusion_state == 3'd0) begin
      if (pod_s_ld0_probe_c) begin
        pod_l0_s0_req_valid_c = 1'b1;
        pod_l0_s0_req_pa_c    = s0_ld_addr_c;
      end
      if (pod_s_ld1_probe_c) begin
        pod_l0_s1_req_valid_c = 1'b1;
        pod_l0_s1_req_pa_c    = s1_ld_addr_c;
      end
      if (s0_commit_now_c) begin
        for (int unsigned k = 0; k < POD_W; k++) begin
          if ((2'(k) < s0_n_c) && s0_is_st_c[k]) begin
            pod_l0_s0_wr_next_c    = 1'b1;
            pod_l0_s0_wr_pa_next_c = s0_maddr_c[k];
          end
        end
      end
      if (s1_commit_now_c) begin
        for (int unsigned k = 0; k < POD_W; k++) begin
          if ((2'(k) < s1_n_c) && s1_is_st_c[k]) begin
            pod_l0_s1_wr_next_c    = 1'b1;
            pod_l0_s1_wr_pa_next_c = s1_maddr_c[k];
          end
        end
      end
    end
  end

  always_ff @(posedge clk) begin : ff_pod_l0_wr_reg
    if (rst) begin
      pod_l0_s0_wr_q    <= 1'b0;
      pod_l0_s0_wr_pa_q <= 64'd0;
      pod_l0_s1_wr_q    <= 1'b0;
      pod_l0_s1_wr_pa_q <= 64'd0;
    end else begin
      pod_l0_s0_wr_q    <= pod_l0_s0_wr_next_c;
      pod_l0_s0_wr_pa_q <= pod_l0_s0_wr_pa_next_c;
      pod_l0_s1_wr_q    <= pod_l0_s1_wr_next_c;
      pod_l0_s1_wr_pa_q <= pod_l0_s1_wr_pa_next_c;
    end
  end

  assign pod_l0_s0_wr_valid_c = pod_l0_s0_wr_q;
  assign pod_l0_s0_wr_pa_c    = pod_l0_s0_wr_pa_q;
  assign pod_l0_s1_wr_valid_c = pod_l0_s1_wr_q;
  assign pod_l0_s1_wr_pa_c    = pod_l0_s1_wr_pa_q;

  // Fusion step telemetry & DROB retirement feed
  localparam int unsigned POD_EV_W = (POD_MAX_W <= 1) ? 1 : $clog2(POD_MAX_W);

  always_comb begin : pod_drob_ev_comb
    logic [2:0]          idx_v;
    logic [POD_EV_W-1:0] ev_i_v;
    pod_step_uops_c   = 5'd0;
    pod_step_remote_c = 1'b0;
    pod_trap_pulse_c  = 1'b0;
    pod_ev_valid_c    = {POD_MAX_W{1'b0}};
    idx_v             = 3'd0;
    ev_i_v            = {POD_EV_W{1'b0}};
    for (int unsigned k = 0; k < POD_MAX_W; k++) begin
      pod_ev_seg_c[k]   = 2'd0;
      pod_ev_pc_c[k]    = 64'd0;
      pod_ev_rd_c[k]    = 5'd0;
      pod_ev_val_c[k]   = 64'd0;
      pod_ev_fault_c[k] = 1'b0;
      pod_ev_cause_c[k] = 6'd0;
    end

    if (pod_exec_en_i) begin
      if (fusion_active) begin
        pod_step_remote_c = f_remote_stall_c;
        if (f_commit_now_c) begin
          pod_step_uops_c  = {2'd0, f_n_c};
          pod_trap_pulse_c = f_trap_c;
          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            if (3'(k) < f_n_c) begin
              pod_ev_valid_c[k] = 1'b1;
              pod_ev_seg_c[k]   = {1'b0, f_slice_c[k]};
              pod_ev_pc_c[k]    = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[k]    = f_reg_we_c[k] ? f_rd_c[k] : 5'd0;
              pod_ev_val_c[k]   = f_res_c[k];
              pod_ev_fault_c[k] = f_trap_c && (3'(k) + 3'd1 == f_n_c);
              pod_ev_cause_c[k] = 6'd3;
            end
          end
        end
      end else if (fusion_state == 3'd0) begin
        pod_step_uops_c = (s0_commit_now_c ? {3'd0, s0_n_c} : 5'd0) +
                          (s1_commit_now_c ? {3'd0, s1_n_c} : 5'd0);
        if (s0_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              ev_i_v                 = idx_v[POD_EV_W-1:0];
              pod_ev_valid_c[ev_i_v] = 1'b1;
              pod_ev_seg_c[ev_i_v]   = 2'd0;
              pod_ev_pc_c[ev_i_v]    = pod_s0_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[ev_i_v]    = s0_reg_we_c[k] ? s0_rd_c[k] : 5'd0;
              pod_ev_val_c[ev_i_v]   = s0_res_c[k];
              idx_v                  = idx_v + 3'd1;
            end
          end
        end
        if (s1_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              ev_i_v                 = idx_v[POD_EV_W-1:0];
              pod_ev_valid_c[ev_i_v] = 1'b1;
              pod_ev_seg_c[ev_i_v]   = 2'd1;
              pod_ev_pc_c[ev_i_v]    = pod_s1_pc_q + {59'd0, 3'(k), 2'b00};
              pod_ev_rd_c[ev_i_v]    = s1_reg_we_c[k] ? s1_rd_c[k] : 5'd0;
              pod_ev_val_c[ev_i_v]   = s1_res_c[k];
              idx_v                  = idx_v + 3'd1;
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Pod IMEM Fetch & DMEM Bus Request Outputs (Pipelined II=1 Streaming!)
  // -------------------------------------------------------------------------
  wire pod_f_flush_c  = fusion_active && ((f_commit_now_c && (f_br_taken_c || f_trap_c)) ||
                                          fault_or_irq_i || split_req_i);
  wire pod_s0_flush_c = (fusion_state == 3'd0) && s0_commit_now_c && s0_br_taken_c;
  wire pod_s1_flush_c = (fusion_state == 3'd0) && s1_commit_now_c && s1_br_taken_c;

  // Lockstep response pop in Fused mode; independent pop in Split mode
  wire pod_f_rsp_both_c = pod_s0_if_pend_q && pod_s1_if_pend_q &&
                          c0_imem_rsp_valid_i && c1_imem_rsp_valid_i;
  wire pod_s0_rsp_pop_c = fusion_active ? pod_f_rsp_both_c
                                        : (pod_s0_if_pend_q && c0_imem_rsp_valid_i);
  wire pod_s1_rsp_pop_c = fusion_active ? pod_f_rsp_both_c
                                        : (pod_s1_if_pend_q && c1_imem_rsp_valid_i);

  assign pod_c0_imem_rsp_ready = pod_exec_en_i && pod_s0_rsp_pop_c;
  assign pod_c1_imem_rsp_ready = pod_exec_en_i && pod_s1_rsp_pop_c;

  wire [3:0] pod_s0_fq_after_pop_c = pod_s0_fq_cnt_q
                                   - (fusion_active ? (f_commit_now_c ? {1'b0, f_n_c} : 4'd0)
                                                    : (s0_commit_now_c ? {2'd0, s0_n_c} : 4'd0))
                                   + ((pod_s0_rsp_pop_c && !pod_s0_if_kill_q && !fusion_trans_hold)
                                      ? (fusion_active ? 4'(POD_MAX_W) : 4'(POD_W)) : 4'd0);
  wire [3:0] pod_s1_fq_after_pop_c = pod_s1_fq_cnt_q
                                   - (s1_commit_now_c ? {2'd0, s1_n_c} : 4'd0)
                                   + ((pod_s1_rsp_pop_c && !pod_s1_if_kill_q && !fusion_trans_hold && !fusion_active)
                                      ? 4'(POD_W) : 4'd0);

  wire pod_f_issue_pair_c = pod_exec_en_i && fusion_active && !pod_s0_halted_q &&
                            !pod_f_flush_c && !pod_prev_trans_q &&
                            (!pod_s0_if_pend_q || pod_f_rsp_both_c) &&
                            (!pod_s1_if_pend_q || pod_f_rsp_both_c) &&
                            (pod_s0_fq_after_pop_c <= 4'(POD_FQ_N - POD_MAX_W));
  wire pod_s0_issue_c     = pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[0] &&
                            !pod_s0_halted_q && !pod_s0_flush_c && !pod_prev_trans_q &&
                            (!pod_s0_if_pend_q || pod_s0_rsp_pop_c) &&
                            (pod_s0_fq_after_pop_c <= 4'(POD_FQ_N - POD_W));
  wire pod_s1_issue_c     = pod_exec_en_i && (fusion_state == 3'd0) && core_en_i[1] &&
                            !pod_s1_halted_q && !pod_s1_flush_c && !pod_prev_trans_q &&
                            (!pod_s1_if_pend_q || pod_s1_rsp_pop_c) &&
                            (pod_s1_fq_after_pop_c <= 4'(POD_FQ_N - POD_W));

  assign pod_c0_imem_req_valid = fusion_active ? (pod_f_issue_pair_c && c1_imem_req_ready_i) : pod_s0_issue_c;
  assign pod_c1_imem_req_valid = fusion_active ? (pod_f_issue_pair_c && c0_imem_req_ready_i) : pod_s1_issue_c;
  assign pod_c0_imem_req_addr  = pod_s0_if_pc_q;
  assign pod_c1_imem_req_addr  = fusion_active ? (pod_s0_if_pc_q + 64'(POD_W * 4)) : pod_s1_if_pc_q;
  assign pod_c0_imem_req_size  = (POD_W == 2) ? 3'd3 : 3'd2;
  assign pod_c1_imem_req_size  = (POD_W == 2) ? 3'd3 : 3'd2;

  assign pod_c0_dmem_req_valid = (pod_dm0_st_q == POD_DM_REQ);
  assign pod_c0_dmem_req_we    = pod_dm0_we_q;
  assign pod_c0_dmem_req_addr  = pod_dm0_addr_q;
  assign pod_c0_dmem_req_size  = 3'd3;
  assign pod_c0_dmem_req_wstrb = pod_dm0_wstrb_q;
  assign pod_c0_dmem_req_wdata = pod_dm0_wdata_q;
  assign pod_c0_dmem_rsp_ready = (pod_dm0_st_q == POD_DM_RSP);

  assign pod_c1_dmem_req_valid = (pod_dm1_st_q == POD_DM_REQ);
  assign pod_c1_dmem_req_we    = pod_dm1_we_q;
  assign pod_c1_dmem_req_addr  = pod_dm1_addr_q;
  assign pod_c1_dmem_req_size  = 3'd3;
  assign pod_c1_dmem_req_wstrb = pod_dm1_wstrb_q;
  assign pod_c1_dmem_req_wdata = pod_dm1_wdata_q;
  assign pod_c1_dmem_rsp_ready = (pod_dm1_st_q == POD_DM_RSP);

  // -------------------------------------------------------------------------
  // Unreset Clock-Only Bulk Storage Writes (Slang `[RegisterHasNoReset]` clean)
  // -------------------------------------------------------------------------
  always_ff @(posedge clk) begin : pod_bulk_sram_ff
    logic [2:0] fq0_t_v, fq1_t_v, sq_t_v;
    logic [7:0] seq_v;
    if (pod_exec_en_i) begin
      // 1. Refill line buffers
      if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q && (pod_ld0_st_q == POD_LD_REFILL)) begin
        pod_s0_fbuf_q[{pod_ld0_beat_q, 6'd0} +: 64] <= pod_c0_dmem_rsp_rdata_c;
      end
      if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q && (pod_ld1_st_q == POD_LD_REFILL)) begin
        pod_s1_fbuf_q[{pod_ld1_beat_q, 6'd0} +: 64] <= pod_c1_dmem_rsp_rdata_c;
      end

      // 2. Fetch Queue payload pushes
      fq0_t_v = pod_s0_fq_tail_q;
      fq1_t_v = pod_s1_fq_tail_q;
      if (fusion_active) begin
        if (pod_f_rsp_both_c && !pod_s0_if_kill_q && !pod_f_flush_c && !fusion_trans_hold) begin
          pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[31:0];
          fq0_t_v               = fq0_t_v + 3'd1;
          if (POD_W == 2) begin
            pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[63:32];
            fq0_t_v               = fq0_t_v + 3'd1;
          end
          pod_s0_fq_q[fq0_t_v] <= c1_imem_rsp_rdata_i[31:0];
          fq0_t_v               = fq0_t_v + 3'd1;
          if (POD_W == 2) begin
            pod_s0_fq_q[fq0_t_v] <= c1_imem_rsp_rdata_i[63:32];
          end
        end
      end else if (fusion_state == 3'd0) begin
        if (pod_s0_rsp_pop_c && !pod_s0_if_kill_q && !pod_s0_flush_c) begin
          pod_s0_fq_q[fq0_t_v] <= c0_imem_rsp_rdata_i[31:0];
          if (POD_W == 2) pod_s0_fq_q[fq0_t_v + 3'd1] <= c0_imem_rsp_rdata_i[63:32];
        end
        if (pod_s1_rsp_pop_c && !pod_s1_if_kill_q && !pod_s1_flush_c) begin
          pod_s1_fq_q[fq1_t_v] <= c1_imem_rsp_rdata_i[31:0];
          if (POD_W == 2) pod_s1_fq_q[fq1_t_v + 3'd1] <= c1_imem_rsp_rdata_i[63:32];
        end
      end

      // 3. Architectural GPR & Joint LSQ Store Queue payload writes
      sq_t_v = pod_sq_tail_q;
      seq_v  = pod_global_seq_q;
      if (fusion_active && f_commit_now_c) begin
        for (int unsigned k = 0; k < POD_MAX_W; k++) begin
          if (3'(k) < f_n_c) begin
            if (f_reg_we_c[k]) pod_s0_rf_q[f_rd_c[k]] <= f_res_c[k];
            if (f_is_st_c[k]) begin
              pod_sq_addr_q[sq_t_v]  <= {f_mem_addr_c[k][63:3], 3'd0};
              pod_sq_wdata_q[sq_t_v] <= f_st_wdata_c[k];
              pod_sq_wstrb_q[sq_t_v] <= f_st_wstrb_c[k];
              pod_sq_seq_q[sq_t_v]   <= seq_v + 8'(k);
              pod_sq_slice_q[sq_t_v] <= f_slice_c[k];
              sq_t_v                  = sq_t_v + 3'd1;
            end
          end
        end
      end else if (fusion_state == 3'd0) begin
        if (s0_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              if (s0_reg_we_c[k]) pod_s0_rf_q[s0_rd_c[k]] <= s0_res_c[k];
              if (s0_is_st_c[k]) begin
                pod_sq_addr_q[sq_t_v]  <= {s0_maddr_c[k][63:3], 3'd0};
                pod_sq_wdata_q[sq_t_v] <= s0_swdata_c[k];
                pod_sq_wstrb_q[sq_t_v] <= s0_swstrb_c[k];
                pod_sq_seq_q[sq_t_v]   <= seq_v;
                pod_sq_slice_q[sq_t_v] <= 1'b0;
                sq_t_v                  = sq_t_v + 3'd1;
              end
            end
          end
        end
        if (s1_commit_now_c) begin
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              if (s1_reg_we_c[k]) pod_s1_rf_q[s1_rd_c[k]] <= s1_res_c[k];
              if (s1_is_st_c[k]) begin
                pod_sq_addr_q[sq_t_v]  <= {s1_maddr_c[k][63:3], 3'd0};
                pod_sq_wdata_q[sq_t_v] <= s1_swdata_c[k];
                pod_sq_wstrb_q[sq_t_v] <= s1_swstrb_c[k];
                pod_sq_seq_q[sq_t_v]   <= seq_v + 8'd1;
                pod_sq_slice_q[sq_t_v] <= 1'b1;
                sq_t_v                  = sq_t_v + 3'd1;
              end
            end
          end
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Resettable Pairwise Pod Control, Steering, LSQ Drain & Fetch/Load FSMs
  // -------------------------------------------------------------------------
  always_ff @(posedge clk) begin : pod_ctl_ff
    logic [3:0]  sq_cnt_v;
    logic [2:0]  sq_head_v, sq_tail_v;
    logic [31:0] fresh_next_v;
    logic        sq_pop_v;
    logic        f_fire_if_v;
    logic        s0_fire_if_v, s1_fire_if_v;

    if (rst) begin
      pod_s0_pc_q            <= CORE0_RESET_PC;
      pod_s1_pc_q            <= CORE1_RESET_PC;
      pod_s0_rf_valid_q      <= 32'd0;
      pod_s1_rf_valid_q      <= 32'd0;
      pod_s0_fq_head_q       <= 3'd0;
      pod_s0_fq_tail_q       <= 3'd0;
      pod_s0_fq_cnt_q        <= 4'd0;
      pod_s1_fq_head_q       <= 3'd0;
      pod_s1_fq_tail_q       <= 3'd0;
      pod_s1_fq_cnt_q        <= 4'd0;
      pod_s0_if_pc_q         <= CORE0_RESET_PC;
      pod_s1_if_pc_q         <= CORE1_RESET_PC;
      pod_s0_if_pend_q       <= 1'b0;
      pod_s1_if_pend_q       <= 1'b0;
      pod_s0_if_kill_q       <= 1'b0;
      pod_s1_if_kill_q       <= 1'b0;
      pod_prev_fused_q       <= 1'b0;
      pod_prev_trans_q       <= 1'b0;
      rd_slice_q             <= 32'd0;
      rd_fresh_q             <= 32'd0;
      steer_rr_q             <= 1'b0;
      pod_global_seq_q       <= 8'd0;
      pod_sq_head_q          <= 3'd0;
      pod_sq_tail_q          <= 3'd0;
      pod_sq_cnt_q           <= 4'd0;
      pod_sq_draining_q      <= 1'b0;
      pod_sq_drain_slice_q   <= 1'b0;
      pod_ld0_st_q           <= POD_LD_IDLE;
      pod_ld1_st_q           <= POD_LD_IDLE;
      pod_ld0_addr_q         <= 64'd0;
      pod_ld1_addr_q         <= 64'd0;
      pod_ld0_beat_q         <= 3'd0;
      pod_ld1_beat_q         <= 3'd0;
      pod_ld0_saved_q        <= 64'd0;
      pod_ld1_saved_q        <= 64'd0;
      pod_ld0_refill_dirty_q <= 1'b0;
      pod_ld1_refill_dirty_q <= 1'b0;
      pod_f_hold_n_q         <= 3'd0;
      pod_f_hold_slice_q     <= {POD_MAX_W{1'b0}};
      pod_f_hold_co_q        <= 3'd0;
      pod_f_hold_lb_q        <= 3'd0;
      pod_s0_hold_n_q        <= 2'd0;
      pod_s1_hold_n_q        <= 2'd0;
      pod_dm0_st_q           <= POD_DM_IDLE;
      pod_dm1_st_q           <= POD_DM_IDLE;
      pod_dm0_for_sq_q       <= 1'b0;
      pod_dm1_for_sq_q       <= 1'b0;
      pod_dm0_we_q           <= 1'b0;
      pod_dm1_we_q           <= 1'b0;
      pod_dm0_addr_q         <= 64'd0;
      pod_dm1_addr_q         <= 64'd0;
      pod_dm0_wstrb_q        <= 8'd0;
      pod_dm1_wstrb_q        <= 8'd0;
      pod_dm0_wdata_q        <= 64'd0;
      pod_dm1_wdata_q        <= 64'd0;
      pod_s0_retire_cnt_q    <= 32'd0;
      pod_s1_retire_cnt_q    <= 32'd0;
      pod_s0_halted_q        <= 1'b0;
      pod_s1_halted_q        <= 1'b0;
      pod_co_steered_cnt_q   <= 32'd0;
      pod_local_bypass_cnt_q <= 32'd0;
      pod_remote_stall_cnt_q <= 32'd0;
      pod_lsq_fwd_cnt_q      <= 32'd0;
      pod_lsq_stall_cnt_q    <= 32'd0;
    end else if (pod_exec_en_i) begin
      pod_prev_fused_q <= fusion_active;
      pod_prev_trans_q <= fusion_trans_hold;

      // ---------------------------------------------------------------------
      // 1. DMEM Bus FSMs (Slice 0 & Slice 1) + Joint LSQ FIFO Drain
      // ---------------------------------------------------------------------
      sq_pop_v  = 1'b0;
      sq_cnt_v  = pod_sq_cnt_q;
      sq_head_v = pod_sq_head_q;
      sq_tail_v = pod_sq_tail_q;

      // Slice 0 DMEM channel
      unique case (pod_dm0_st_q)
        POD_DM_REQ: begin
          if (pod_c0_dmem_req_ready_c) pod_dm0_st_q <= POD_DM_RSP;
        end
        POD_DM_RSP: begin
          if (pod_c0_dmem_rsp_valid_c) begin
            pod_dm0_st_q <= POD_DM_IDLE;
            if (pod_dm0_for_sq_q) begin
              sq_pop_v          = 1'b1;
              pod_sq_draining_q <= 1'b0;
            end
          end
        end
        default: ;
      endcase

      // Slice 1 DMEM channel
      unique case (pod_dm1_st_q)
        POD_DM_REQ: begin
          if (pod_c1_dmem_req_ready_c) pod_dm1_st_q <= POD_DM_RSP;
        end
        POD_DM_RSP: begin
          if (pod_c1_dmem_rsp_valid_c) begin
            pod_dm1_st_q <= POD_DM_IDLE;
            if (pod_dm1_for_sq_q) begin
              sq_pop_v          = 1'b1;
              pod_sq_draining_q <= 1'b0;
            end
          end
        end
        default: ;
      endcase

      if (sq_pop_v) begin
        sq_head_v = sq_head_v + 3'd1;
        sq_cnt_v  = sq_cnt_v - 4'd1;
      end

      // Launch next DMEM transaction: SQ drain ALWAYS takes priority over refill
      // so shared RAM is 100% up-to-date before any Tile-L0 miss refills!
      if (!pod_sq_draining_q && !sq_pop_v && (sq_cnt_v != 4'd0)) begin
        if (!pod_sq_slice_q[sq_head_v] && (pod_dm0_st_q == POD_DM_IDLE)) begin
          pod_sq_draining_q    <= 1'b1;
          pod_sq_drain_slice_q <= 1'b0;
          pod_dm0_st_q         <= POD_DM_REQ;
          pod_dm0_for_sq_q     <= 1'b1;
          pod_dm0_we_q         <= 1'b1;
          pod_dm0_addr_q       <= pod_sq_addr_q[sq_head_v];
          pod_dm0_wstrb_q      <= pod_sq_wstrb_q[sq_head_v];
          pod_dm0_wdata_q      <= pod_sq_wdata_q[sq_head_v];
        end else if (pod_sq_slice_q[sq_head_v] && (pod_dm1_st_q == POD_DM_IDLE)) begin
          pod_sq_draining_q    <= 1'b1;
          pod_sq_drain_slice_q <= 1'b1;
          pod_dm1_st_q         <= POD_DM_REQ;
          pod_dm1_for_sq_q     <= 1'b1;
          pod_dm1_we_q         <= 1'b1;
          pod_dm1_addr_q       <= pod_sq_addr_q[sq_head_v];
          pod_dm1_wstrb_q      <= pod_sq_wstrb_q[sq_head_v];
          pod_dm1_wdata_q      <= pod_sq_wdata_q[sq_head_v];
        end
      end else if (sq_cnt_v == 4'd0) begin
        // Issue Tile-L0 refill or uncached load beats when SQ is completely drained
        if ((pod_dm0_st_q == POD_DM_IDLE) && !fusion_trans_hold) begin
          if (pod_ld0_st_q == POD_LD_REFILL) begin
            pod_dm0_st_q     <= POD_DM_REQ;
            pod_dm0_for_sq_q <= 1'b0;
            pod_dm0_we_q     <= 1'b0;
            pod_dm0_addr_q   <= {pod_ld0_addr_q[63:6], pod_ld0_beat_q, 3'd0};
            pod_dm0_wstrb_q  <= 8'd0;
            pod_dm0_wdata_q  <= 64'd0;
          end else if (pod_ld0_st_q == POD_LD_UNCACHED) begin
            pod_dm0_st_q     <= POD_DM_REQ;
            pod_dm0_for_sq_q <= 1'b0;
            pod_dm0_we_q     <= 1'b0;
            pod_dm0_addr_q   <= {pod_ld0_addr_q[63:3], 3'd0};
            pod_dm0_wstrb_q  <= 8'd0;
            pod_dm0_wdata_q  <= 64'd0;
          end
        end
        if ((pod_dm1_st_q == POD_DM_IDLE) && !fusion_trans_hold) begin
          if (pod_ld1_st_q == POD_LD_REFILL) begin
            pod_dm1_st_q     <= POD_DM_REQ;
            pod_dm1_for_sq_q <= 1'b0;
            pod_dm1_we_q     <= 1'b0;
            pod_dm1_addr_q   <= {pod_ld1_addr_q[63:6], pod_ld1_beat_q, 3'd0};
            pod_dm1_wstrb_q  <= 8'd0;
            pod_dm1_wdata_q  <= 64'd0;
          end else if (pod_ld1_st_q == POD_LD_UNCACHED) begin
            pod_dm1_st_q     <= POD_DM_REQ;
            pod_dm1_for_sq_q <= 1'b0;
            pod_dm1_we_q     <= 1'b0;
            pod_dm1_addr_q   <= {pod_ld1_addr_q[63:3], 3'd0};
            pod_dm1_wstrb_q  <= 8'd0;
            pod_dm1_wdata_q  <= 64'd0;
          end
        end
      end

      // ---------------------------------------------------------------------
      // 2. Mode-Transition Quiescence Barrier (`FS_STOP_ADMIT/DRAIN/SPLIT/RESTORE`)
      // ---------------------------------------------------------------------
      if (fusion_trans_hold) begin
        // Flush fetch queues & resync fetch PCs to exact committed architectural PCs
        pod_s0_fq_head_q <= 3'd0;
        pod_s0_fq_tail_q <= 3'd0;
        pod_s0_fq_cnt_q  <= 4'd0;
        pod_s1_fq_head_q <= 3'd0;
        pod_s1_fq_tail_q <= 3'd0;
        pod_s1_fq_cnt_q  <= 4'd0;
        pod_s0_if_pc_q   <= pod_s0_pc_q;
        pod_s1_if_pc_q   <= pod_s1_pc_q;
        pod_ld0_st_q           <= POD_LD_IDLE;
        pod_ld1_st_q           <= POD_LD_IDLE;
        pod_ld0_refill_dirty_q <= 1'b0;
        pod_ld1_refill_dirty_q <= 1'b0;
        pod_f_hold_n_q         <= 3'd0;
        pod_s0_hold_n_q        <= 2'd0;
        pod_s1_hold_n_q        <= 2'd0;
        rd_slice_q             <= 32'd0;
        rd_fresh_q             <= 32'd0;

        // Drain any remaining in-flight IMEM responses cleanly
        if (pod_s0_if_pend_q && c0_imem_rsp_valid_i && pod_c0_imem_rsp_ready) begin
          pod_s0_if_pend_q <= 1'b0;
          pod_s0_if_kill_q <= 1'b0;
        end else if (pod_s0_if_pend_q) begin
          pod_s0_if_kill_q <= 1'b1;
        end
        if (pod_s1_if_pend_q && c1_imem_rsp_valid_i && pod_c1_imem_rsp_ready) begin
          pod_s1_if_pend_q <= 1'b0;
          pod_s1_if_kill_q <= 1'b0;
        end else if (pod_s1_if_pend_q) begin
          pod_s1_if_kill_q <= 1'b1;
        end
      end else if (fusion_active) begin
        // -------------------------------------------------------------------
        // 3A. FUSED MODE (`FS_FUSED_RUN`) Execution, Steering & Fetch Update
        // -------------------------------------------------------------------
        // 1-cycle pod ring broadcast clears previous cycle's freshness
        fresh_next_v = 32'd0;

        // Telemetry updates
        if (f_remote_stall_c) pod_remote_stall_cnt_q <= pod_remote_stall_cnt_q + 32'd1;
        if (f_lsq_stall_c)    pod_lsq_stall_cnt_q    <= pod_lsq_stall_cnt_q + 32'd1;

        // Load slot FSM updates
        if (f_commit_now_c) begin
          pod_ld0_st_q           <= POD_LD_IDLE;
          pod_ld1_st_q           <= POD_LD_IDLE;
          pod_ld0_refill_dirty_q <= 1'b0;
          pod_ld1_refill_dirty_q <= 1'b0;
          pod_f_hold_n_q         <= 3'd0;
          pod_s0_pc_q            <= f_next_pc_c;
          pod_s0_retire_cnt_q    <= pod_s0_retire_cnt_q + {29'd0, f_n_c};
          pod_global_seq_q       <= pod_global_seq_q + {5'd0, f_n_c};
          pod_co_steered_cnt_q   <= pod_co_steered_cnt_q +
                                    {29'd0, (pod_f_holding_c ? pod_f_hold_co_q : f_co_steer_add_c)};
          pod_local_bypass_cnt_q <= pod_local_bypass_cnt_q +
                                    {29'd0, (pod_f_holding_c ? pod_f_hold_lb_q : f_local_byp_add_c)};
          pod_lsq_fwd_cnt_q      <= pod_lsq_fwd_cnt_q + {30'd0, f_lsq_fwd_add_c};
          steer_rr_q             <= ~steer_rr_q;
          if (f_halted_c) pod_s0_halted_q <= 1'b1;

          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            if (3'(k) < f_n_c) begin
              if (f_reg_we_c[k]) begin
                pod_s0_rf_valid_q[f_rd_c[k]] <= 1'b1;
                rd_slice_q[f_rd_c[k]]        <= f_slice_c[k];
                fresh_next_v[f_rd_c[k]]       = 1'b1;
              end
              if (f_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (f_hold_start_c) begin
          // Latch frozen bundle length & slice assignment for hold duration
          pod_f_hold_n_q  <= f_n_c;
          pod_f_hold_co_q <= f_co_steer_add_c;
          pod_f_hold_lb_q <= f_local_byp_add_c;
          for (int unsigned k = 0; k < POD_MAX_W; k++) begin
            pod_f_hold_slice_q[k] <= f_slice_c[k];
          end
          // Start waiting on 1 or 2 Tile-L0 / refill loads in parallel!
          if (f_ld0_need_c) begin
            pod_ld0_addr_q         <= f_ld0_addr_c;
            pod_ld0_beat_q         <= 3'd0;
            pod_ld0_refill_dirty_q <= 1'b0;
            if (!mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld0_addr_c)) pod_ld0_st_q <= POD_LD_UNCACHED;
            else if (pod_l0_s0_conflict_w)                          pod_ld0_st_q <= POD_LD_RETRY;
            else if (pod_l0_s0_req_hit_w)                           pod_ld0_st_q <= POD_LD_WAIT_L0;
            else                                                    pod_ld0_st_q <= POD_LD_REFILL;
          end
          if (f_ld1_need_c) begin
            pod_ld1_addr_q         <= f_ld1_addr_c;
            pod_ld1_beat_q         <= 3'd0;
            pod_ld1_refill_dirty_q <= 1'b0;
            if (!mosaic_cfg_pkg::mosaic_pa_cacheable(f_ld1_addr_c)) pod_ld1_st_q <= POD_LD_UNCACHED;
            else if (pod_l0_s1_conflict_w)                          pod_ld1_st_q <= POD_LD_RETRY;
            else if (pod_l0_s1_req_hit_w)                           pod_ld1_st_q <= POD_LD_WAIT_L0;
            else                                                    pod_ld1_st_q <= POD_LD_REFILL;
          end
        end else if (pod_f_holding_c) begin
          // Advance held Slot 0
          unique case (pod_ld0_st_q)
            POD_LD_RETRY: begin
              if (!pod_l0_s0_conflict_w) begin
                if (pod_l0_s0_req_hit_w) pod_ld0_st_q <= POD_LD_WAIT_L0;
                else begin
                  pod_ld0_st_q           <= POD_LD_REFILL;
                  pod_ld0_beat_q         <= 3'd0;
                  pod_ld0_refill_dirty_q <= 1'b0;
                end
              end
            end
            POD_LD_WAIT_L0: begin
              if (pod_l0_s0_rsp_valid_w) begin
                pod_ld0_saved_q <= pod_l0_s0_rsp_rdata_w;
                pod_ld0_st_q    <= POD_LD_DONE;
              end
            end
            POD_LD_REFILL: begin
              if (pod_ld0_snoop_hit_c) pod_ld0_refill_dirty_q <= 1'b1;
              if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
                if (pod_ld0_beat_q == 3'd7) begin
                  if (pod_ld0_refill_dirty_q) begin
                    pod_ld0_beat_q         <= 3'd0;
                    pod_ld0_refill_dirty_q <= 1'b0;
                  end else begin
                    pod_ld0_saved_q <= pod_s0_fbuf_next_c[{pod_ld0_addr_q[5:3], 6'd0} +: 64];
                    pod_ld0_st_q    <= POD_LD_DONE;
                  end
                end else begin
                  pod_ld0_beat_q <= pod_ld0_beat_q + 3'd1;
                end
              end
            end
            POD_LD_UNCACHED: begin
              if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
                pod_ld0_saved_q <= pod_c0_dmem_rsp_rdata_c;
                pod_ld0_st_q    <= POD_LD_DONE;
              end
            end
            default: ;
          endcase

          // Advance held Slot 1
          unique case (pod_ld1_st_q)
            POD_LD_RETRY: begin
              if (!pod_l0_s1_conflict_w) begin
                if (pod_l0_s1_req_hit_w) pod_ld1_st_q <= POD_LD_WAIT_L0;
                else begin
                  pod_ld1_st_q           <= POD_LD_REFILL;
                  pod_ld1_beat_q         <= 3'd0;
                  pod_ld1_refill_dirty_q <= 1'b0;
                end
              end
            end
            POD_LD_WAIT_L0: begin
              if (pod_l0_s1_rsp_valid_w) begin
                pod_ld1_saved_q <= pod_l0_s1_rsp_rdata_w;
                pod_ld1_st_q    <= POD_LD_DONE;
              end
            end
            POD_LD_REFILL: begin
              if (pod_ld1_snoop_hit_c) pod_ld1_refill_dirty_q <= 1'b1;
              if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
                if (pod_ld1_beat_q == 3'd7) begin
                  if (pod_ld1_refill_dirty_q) begin
                    pod_ld1_beat_q         <= 3'd0;
                    pod_ld1_refill_dirty_q <= 1'b0;
                  end else begin
                    pod_ld1_saved_q <= pod_s1_fbuf_next_c[{pod_ld1_addr_q[5:3], 6'd0} +: 64];
                    pod_ld1_st_q    <= POD_LD_DONE;
                  end
                end else begin
                  pod_ld1_beat_q <= pod_ld1_beat_q + 3'd1;
                end
              end
            end
            POD_LD_UNCACHED: begin
              if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
                pod_ld1_saved_q <= pod_c1_dmem_rsp_rdata_c;
                pod_ld1_st_q    <= POD_LD_DONE;
              end
            end
            default: ;
          endcase
        end

        rd_fresh_q <= fresh_next_v;

        // Fused Fetch Queue & Lockstep Dual-Port IMEM Pipeline
        f_fire_if_v = pod_c0_imem_req_valid && c0_imem_req_ready_i &&
                      pod_c1_imem_req_valid && c1_imem_req_ready_i;

        if (pod_f_flush_c) begin
          pod_s0_fq_head_q <= 3'd0;
          pod_s0_fq_tail_q <= 3'd0;
          pod_s0_fq_cnt_q  <= 4'd0;
          pod_s0_if_pc_q   <= f_commit_now_c ? f_next_pc_c : pod_s0_pc_q;
          if (pod_f_rsp_both_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s1_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s0_if_pend_q || pod_s1_if_pend_q) begin
            pod_s0_if_kill_q <= 1'b1;
            pod_s1_if_kill_q <= 1'b1;
          end
        end else begin
          if (f_commit_now_c) begin
            pod_s0_fq_head_q <= pod_s0_fq_head_q + f_n_c;
          end
          if (pod_f_rsp_both_c && !pod_s0_if_kill_q) begin
            pod_s0_fq_tail_q <= pod_s0_fq_tail_q + 3'(POD_MAX_W);
          end
          pod_s0_fq_cnt_q <= pod_s0_fq_after_pop_c;

          if (f_fire_if_v) begin
            pod_s0_if_pc_q   <= pod_s0_if_pc_q + 64'(POD_MAX_W * 4);
            pod_s0_if_pend_q <= 1'b1;
            pod_s1_if_pend_q <= 1'b1;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_f_rsp_both_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s1_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end
        end
      end else begin
        // -------------------------------------------------------------------
        // 3B. SPLIT MODE (`FS_INDEPENDENT`) Independent Slice 0 & Slice 1
        // -------------------------------------------------------------------
        rd_fresh_q <= 32'd0;

        // Slice 0 Commit / Load FSM
        if (s0_lsq_stall_c || s1_lsq_stall_c) begin
          pod_lsq_stall_cnt_q <= pod_lsq_stall_cnt_q + 32'd1;
        end
        if (s0_commit_now_c && s0_lsq_fwd_c) begin
          pod_lsq_fwd_cnt_q <= pod_lsq_fwd_cnt_q + 32'd1;
        end
        if (s1_commit_now_c && s1_lsq_fwd_c) begin
          pod_lsq_fwd_cnt_q <= pod_lsq_fwd_cnt_q + 32'd1;
        end

        if (s0_commit_now_c) begin
          pod_ld0_st_q           <= POD_LD_IDLE;
          pod_ld0_refill_dirty_q <= 1'b0;
          pod_s0_hold_n_q        <= 2'd0;
          pod_s0_pc_q            <= s0_next_pc_c;
          pod_s0_retire_cnt_q    <= pod_s0_retire_cnt_q + {30'd0, s0_n_c};
          pod_global_seq_q       <= pod_global_seq_q + {6'd0, s0_n_c};
          if (s0_halted_c) pod_s0_halted_q <= 1'b1;
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s0_n_c) begin
              if (s0_reg_we_c[k]) pod_s0_rf_valid_q[s0_rd_c[k]] <= 1'b1;
              if (s0_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (s0_hold_start_c) begin
          pod_s0_hold_n_q        <= s0_n_c;
          pod_ld0_addr_q         <= s0_ld_addr_c;
          pod_ld0_beat_q         <= 3'd0;
          pod_ld0_refill_dirty_q <= 1'b0;
          if (!mosaic_cfg_pkg::mosaic_pa_cacheable(s0_ld_addr_c)) pod_ld0_st_q <= POD_LD_UNCACHED;
          else if (pod_l0_s0_req_hit_w)                           pod_ld0_st_q <= POD_LD_WAIT_L0;
          else                                                    pod_ld0_st_q <= POD_LD_REFILL;
        end else if (pod_ld0_st_q == POD_LD_REFILL) begin
          if (pod_ld0_snoop_hit_c) pod_ld0_refill_dirty_q <= 1'b1;
          if (pod_dm0_rsp_fire_c && !pod_dm0_for_sq_q) begin
            if (pod_ld0_beat_q == 3'd7) begin
              pod_ld0_beat_q         <= 3'd0;
              pod_ld0_refill_dirty_q <= 1'b0;
            end else begin
              pod_ld0_beat_q <= pod_ld0_beat_q + 3'd1;
            end
          end
        end

        // Slice 1 Commit / Load FSM (100% independent of Slice 0!)
        if (s1_commit_now_c) begin
          pod_ld1_st_q           <= POD_LD_IDLE;
          pod_ld1_refill_dirty_q <= 1'b0;
          pod_s1_hold_n_q        <= 2'd0;
          pod_s1_pc_q            <= s1_next_pc_c;
          pod_s1_retire_cnt_q    <= pod_s1_retire_cnt_q + {30'd0, s1_n_c};
          if (s1_halted_c) pod_s1_halted_q <= 1'b1;
          for (int unsigned k = 0; k < POD_W; k++) begin
            if (2'(k) < s1_n_c) begin
              if (s1_reg_we_c[k]) pod_s1_rf_valid_q[s1_rd_c[k]] <= 1'b1;
              if (s1_is_st_c[k]) begin
                sq_tail_v = sq_tail_v + 3'd1;
                sq_cnt_v  = sq_cnt_v + 4'd1;
              end
            end
          end
        end else if (s1_hold_start_c) begin
          pod_s1_hold_n_q        <= s1_n_c;
          pod_ld1_addr_q         <= s1_ld_addr_c;
          pod_ld1_beat_q         <= 3'd0;
          pod_ld1_refill_dirty_q <= 1'b0;
          if (!mosaic_cfg_pkg::mosaic_pa_cacheable(s1_ld_addr_c)) pod_ld1_st_q <= POD_LD_UNCACHED;
          else if (pod_l0_s1_req_hit_w)                           pod_ld1_st_q <= POD_LD_WAIT_L0;
          else                                                    pod_ld1_st_q <= POD_LD_REFILL;
        end else if (pod_ld1_st_q == POD_LD_REFILL) begin
          if (pod_ld1_snoop_hit_c) pod_ld1_refill_dirty_q <= 1'b1;
          if (pod_dm1_rsp_fire_c && !pod_dm1_for_sq_q) begin
            if (pod_ld1_beat_q == 3'd7) begin
              pod_ld1_beat_q         <= 3'd0;
              pod_ld1_refill_dirty_q <= 1'b0;
            end else begin
              pod_ld1_beat_q <= pod_ld1_beat_q + 3'd1;
            end
          end
        end

        // Slice 0 Split Fetch Queue
        s0_fire_if_v = pod_c0_imem_req_valid && c0_imem_req_ready_i;
        if (pod_s0_flush_c) begin
          pod_s0_fq_head_q <= 3'd0;
          pod_s0_fq_tail_q <= 3'd0;
          pod_s0_fq_cnt_q  <= 4'd0;
          pod_s0_if_pc_q   <= s0_next_pc_c;
          if (pod_s0_rsp_pop_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
          end else if (pod_s0_if_pend_q) begin
            pod_s0_if_kill_q <= 1'b1;
          end
        end else begin
          if (s0_commit_now_c) pod_s0_fq_head_q <= pod_s0_fq_head_q + {1'b0, s0_n_c};
          if (pod_s0_rsp_pop_c && !pod_s0_if_kill_q) pod_s0_fq_tail_q <= pod_s0_fq_tail_q + 3'(POD_W);
          pod_s0_fq_cnt_q <= pod_s0_fq_after_pop_c;
          if (s0_fire_if_v) begin
            pod_s0_if_pc_q   <= pod_s0_if_pc_q + 64'(POD_W * 4);
            pod_s0_if_pend_q <= 1'b1;
            pod_s0_if_kill_q <= 1'b0;
          end else if (pod_s0_rsp_pop_c) begin
            pod_s0_if_pend_q <= 1'b0;
            pod_s0_if_kill_q <= 1'b0;
          end
        end

        // Slice 1 Split Fetch Queue
        s1_fire_if_v = pod_c1_imem_req_valid && c1_imem_req_ready_i;
        if (pod_s1_flush_c) begin
          pod_s1_fq_head_q <= 3'd0;
          pod_s1_fq_tail_q <= 3'd0;
          pod_s1_fq_cnt_q  <= 4'd0;
          pod_s1_if_pc_q   <= s1_next_pc_c;
          if (pod_s1_rsp_pop_c) begin
            pod_s1_if_pend_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s1_if_pend_q) begin
            pod_s1_if_kill_q <= 1'b1;
          end
        end else begin
          if (s1_commit_now_c) pod_s1_fq_head_q <= pod_s1_fq_head_q + {1'b0, s1_n_c};
          if (pod_s1_rsp_pop_c && !pod_s1_if_kill_q) pod_s1_fq_tail_q <= pod_s1_fq_tail_q + 3'(POD_W);
          pod_s1_fq_cnt_q <= pod_s1_fq_after_pop_c;
          if (s1_fire_if_v) begin
            pod_s1_if_pc_q   <= pod_s1_if_pc_q + 64'(POD_W * 4);
            pod_s1_if_pend_q <= 1'b1;
            pod_s1_if_kill_q <= 1'b0;
          end else if (pod_s1_rsp_pop_c) begin
            pod_s1_if_pend_q <= 1'b0;
            pod_s1_if_kill_q <= 1'b0;
          end
        end
      end

      pod_sq_head_q <= sq_head_v;
      pod_sq_tail_q <= sq_tail_v;
      pod_sq_cnt_q  <= sq_cnt_v;
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire pod_unused_aux_c = pod_prev_fused_q ^ pod_sq_drain_slice_q ^
                          (^f_ld0_lane_c) ^ (^f_ld1_lane_c) ^ s0_ld_lane_c ^ s1_ld_lane_c ^
                          (^f_mem_f3_c[0]) ^ (^s0_mf3_c[0]) ^ (^s1_mf3_c[0]) ^
                          (^f_is_ld_c[0]) ^ (^s0_is_ld_c[0]) ^ (^s1_is_ld_c[0]) ^
                          (^pod_s0_dbg_reg_w) ^ (^pod_s1_dbg_reg_w) ^
                          (^pod_co_steered_cnt_q) ^ (^pod_local_bypass_cnt_q) ^
                          (^pod_remote_stall_cnt_q) ^ (^pod_lsq_fwd_cnt_q) ^ (^pod_lsq_stall_cnt_q) ^
                          (^pod_l0_dual_bank_hit_cnt_w) ^ (^pod_l0_flash_inv_cnt_w) ^
                          (^pod_l0_bank_conflict_cnt_w);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mosaic_pod_legacy_engine

`default_nettype wire
