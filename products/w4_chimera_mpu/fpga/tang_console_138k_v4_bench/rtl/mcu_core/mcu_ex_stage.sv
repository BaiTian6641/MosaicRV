// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_ex_stage.sv -- Unified Shared Scalar Execution Unit (EX/AGU + Canonical
// `mosaic_alu` [RV64I + RV64B Zba/Zbb/Zbs + Zicond + Chimera Flag-Taps] +
// Canonical `mosaic_branch_cmp` / `mosaic_branch_target` + 16-DSP MulDiv).
//
// Strictly ONE scalar execution backend serving BOTH:
//   * Native 6-Stage `CORE_NPIPE` & Slow `CORE_EXEC` RV64IMACBV instructions
//   * Translated Chimera-Nano Guest µops (ISA-agnostic microcoded FE, zero FE ALUs!)
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_EX_STAGE_SV_
`define MCU_EX_STAGE_SV_

`default_nettype none

module mcu_ex_stage #(
    parameter logic [63:0] RESET_PC    = 64'h0000_0000_8000_0000,
    parameter bit          PIPE_MUL_EN = 1'b1
) (
    input  logic                     clk_i,
    input  logic                     rst_i,

    // NPIPE Control & ID -> EX Input
    input  logic                     in_npipe_i,
    input  logic                     np_enter_i,
    input  logic                     np_flush_ex_i,
    input  logic                     np_stall_ex_i,
    input  logic                     np_stall_mem_i,
    input  logic                     mem_redir_i,
    input  mcu_core_pkg::id_to_ex_t  id_to_ex_i,

    // Forwarded EX Operands from ID/RF Stage
    input  logic [63:0]              np_rs1_fwd_i,
    input  logic [63:0]              np_rs2_fwd_i,

    // Exposed EX Reg Fields (for ID load-use hazard & forwarding)
    output logic                     ex_v_o,
    output logic [63:0]              ex_pc_o,
    output logic [63:0]              ex_next_pc_o,
    output logic [4:0]               ex_rs1_o,
    output logic [4:0]               ex_rs2_o,
    output logic [4:0]               ex_rd_o,
    output mosaic_pkg::mem_kind_e    ex_mem_kind_o,
    output logic [2:0]               ex_mem_size_o,
    output logic                     ex_mem_signed_o,

    // NPIPE EX -> MEM Output & Unaligned Split Handoff
    output mcu_core_pkg::ex_to_mem_t ex_to_mem_o,
    output logic                     np_ex_split_o,
    output logic [63:0]              np_agu_addr_o,
    output logic [15:0]              np_ex_m16_o,
    output logic [127:0]             np_sp_sh128_o,

    // Authoritative EX -> BPU Resolution Update
    output mcu_core_pkg::bpu_upd_t   bpu_upd_o,

    // Shared CORE_EXEC Scalar Path (Native RV64 + Translated Chimera-Nano µops!)
    input  logic [63:0]              slow_pc_i,
    input  logic                     slow_is_rvc_i,
    input  mosaic_pkg::decode_ctl_t  slow_dec_i,
    input  logic [63:0]              slow_rs1_i,
    input  logic [63:0]              slow_rs2_i,
    input  logic                     slow_imm_ov_i,
    input  logic [63:0]              slow_imm_val_i,
    input  logic                     slow_cmp32_i,
    input  logic                     slow_alu_ext_v_i,
    input  logic [4:0]               slow_alu_ext_op_i,
    input  logic                     slow_alu_cin_i,
    output logic [63:0]              slow_alu_res_o,
    output logic                     slow_br_taken_o,
    output logic                     slow_btgt_taken_o,
    output logic [63:0]              slow_btgt_target_o,

    // Shared 16-DSP MulDiv Unit
    input  logic                     md_req_v_i,
    output logic                     md_req_r_o,
    input  mosaic_pkg::md_op_e       md_op_i,
    input  logic                     md_w_i,
    input  logic [63:0]              md_a_i,
    input  logic [63:0]              md_b_i,
    output logic                     md_res_v_o,
    input  logic                     md_res_r_i,
    output logic [63:0]              md_res_data_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. NPIPE EX Pipeline Register
  // =========================================================================
  id_to_ex_t ex_q;

  always_ff @(posedge clk_i) begin : ff_ex_reg
    if (rst_i) begin
      ex_q         <= '0;
      ex_q.pc      <= RESET_PC;
      ex_q.next_pc <= RESET_PC;
      ex_q.br_tgt  <= RESET_PC;
      ex_q.pred_tgt<= RESET_PC;
      ex_q.pred_cnt<= 2'b01;
    end else if (np_enter_i || np_flush_ex_i) begin
      ex_q.valid   <= 1'b0;
    end else if (in_npipe_i && !np_stall_ex_i) begin
      ex_q         <= id_to_ex_i;
    end
  end

  assign ex_v_o          = ex_q.valid;
  assign ex_pc_o         = ex_q.pc;
  assign ex_next_pc_o    = ex_q.next_pc;
  assign ex_rs1_o        = ex_q.rs1;
  assign ex_rs2_o        = ex_q.rs2;
  assign ex_rd_o         = ex_q.rd;
  assign ex_mem_kind_o   = ex_q.mem_kind;
  assign ex_mem_size_o   = ex_q.mem_size;
  assign ex_mem_signed_o = ex_q.mem_signed;

  // =========================================================================
  // 2. ONE SINGLE Canonical `mosaic_alu` (RV64I + RV64B + Zicond + Flag-Taps)
  //    Serves BOTH 6-stage `CORE_NPIPE` AND `CORE_EXEC` (Native + Chimera FE!)
  // =========================================================================
  wire [63:0] slow_eff_imm_c = slow_imm_ov_i ? slow_imm_val_i : slow_dec_i.imm;
  wire [63:0] np_alu_a_c     = ex_q.is_auipc ? ex_q.pc : (ex_q.uses_rs1 ? np_rs1_fwd_i : 64'd0);
  wire [63:0] np_alu_b_c     = ex_q.uses_imm ? ex_q.imm : np_rs2_fwd_i;
  wire [63:0] slow_alu_a_c   = slow_dec_i.is_auipc ? slow_pc_i : (slow_dec_i.uses_rs1 ? slow_rs1_i : 64'd0);
  wire [63:0] slow_alu_b_c   = (slow_dec_i.uses_imm || slow_imm_ov_i) ? slow_eff_imm_c : slow_rs2_i;

  (* syn_keep = 1 *) wire [63:0] shared_alu_a_c    = in_npipe_i ? np_alu_a_c : slow_alu_a_c;
  (* syn_keep = 1 *) wire [63:0] shared_alu_b_c    = in_npipe_i ? np_alu_b_c : slow_alu_b_c;
  wire [5:0]  shared_alu_op_c   = in_npipe_i ? 6'(ex_q.alu_op) : 6'(slow_dec_i.alu_op);
  wire        shared_ext_v_c    = !in_npipe_i && slow_alu_ext_v_i;
  wire [4:0]  shared_ext_op_c   = slow_alu_ext_op_i;
  wire        shared_cin_c      = slow_alu_cin_i;
  logic [63:0] shared_alu_res_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        shared_alu_zero_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_alu #(
      .XLEN             (64),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b0),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_shared_alu (
      .a           (shared_alu_a_c),
      .b           (shared_alu_b_c),
      .op          (shared_alu_op_c),
      .result      (shared_alu_res_w),
      .zero        (shared_alu_zero_w),
      .ext_valid_i (shared_ext_v_c),
      .ext_op_i    (shared_ext_op_c),
      .cin_i       (shared_cin_c),
      .flag_sz_i   (2'd2) // 32-bit guest flag taps (N, Z, C, V)
  );

  assign slow_alu_res_o = shared_alu_res_w;

  // =========================================================================
  // 3. ONE SINGLE Canonical `mosaic_branch_cmp` (Serves NPIPE + Slow + Guest!)
  // =========================================================================
  wire        cmp32_sgn_c  = !slow_dec_i.branch_funct[1];
  wire [63:0] slow_cmp_a_c = slow_cmp32_i
                           ? (cmp32_sgn_c ? {{32{slow_rs1_i[31]}}, slow_rs1_i[31:0]} : {32'd0, slow_rs1_i[31:0]})
                           : slow_rs1_i;
  wire [63:0] slow_cmp_b_c = slow_cmp32_i
                           ? (cmp32_sgn_c ? {{32{slow_rs2_i[31]}}, slow_rs2_i[31:0]} : {32'd0, slow_rs2_i[31:0]})
                           : slow_rs2_i;

  wire [63:0] br_cmp_a_c   = in_npipe_i ? np_rs1_fwd_i     : slow_cmp_a_c;
  wire [63:0] br_cmp_b_c   = in_npipe_i ? np_rs2_fwd_i     : slow_cmp_b_c;
  wire [2:0]  br_cmp_f3_c  = in_npipe_i ? ex_q.branch_funct : slow_dec_i.branch_funct;
  logic       br_taken_w;

  (* syn_hier = "hard" *) mosaic_branch_cmp #(.XLEN(64)) u_br_cmp (
      .rs1_value    (br_cmp_a_c),
      .rs2_value    (br_cmp_b_c),
      .branch_funct (br_cmp_f3_c),
      .taken        (br_taken_w)
  );

  assign slow_br_taken_o = br_taken_w;

  // =========================================================================
  // 4. NPIPE AGU, BPU Resolver, & EX -> MEM Packet
  // =========================================================================
  logic [63:0] np_agu_addr_c;
  logic        np_ex_is_mem_c;
  logic        np_ex_split_c;
  logic [15:0] np_ex_m16_c;
  logic [127:0] np_sp_sh128_c;

  assign np_agu_addr_c  = np_rs1_fwd_i + ex_q.imm;
  assign np_ex_is_mem_c = (ex_q.mem_kind == mosaic_pkg::MEM_LOAD) ||
                          (ex_q.mem_kind == mosaic_pkg::MEM_STORE);
  assign np_ex_split_c  = ex_q.valid && np_ex_is_mem_c &&
                          (({1'b0, np_agu_addr_c[2:0]} + size_to_bytes(ex_q.mem_size)) > 4'd8);
  assign np_ex_m16_c    = size_to_wstrb16(ex_q.mem_size, np_agu_addr_c[2:0]);
  assign np_sp_sh128_c  = {64'd0, np_rs2_fwd_i} << {np_agu_addr_c[2:0], 3'b000};

  assign np_ex_split_o  = np_ex_split_c;
  assign np_agu_addr_o  = np_agu_addr_c;
  assign np_ex_m16_o    = np_ex_m16_c;
  assign np_sp_sh128_o  = np_sp_sh128_c;

  wire        np_ex_is_ctrl_c      = ex_q.is_branch || ex_q.is_jal || ex_q.is_jalr;
  wire        np_ex_actual_taken_c = ex_q.is_jal || ex_q.is_jalr || (ex_q.is_branch && br_taken_w);
  wire [63:0] np_ex_tgt_c          = ex_q.is_jalr ? {np_agu_addr_c[63:1], 1'b0} : ex_q.br_tgt;
  wire [63:0] np_ex_actual_next_c  = np_ex_actual_taken_c ? np_ex_tgt_c : ex_q.next_pc;
  wire        np_ex_mispred_c      = (np_ex_actual_taken_c != ex_q.pred_taken) ||
                                     (np_ex_actual_taken_c && (np_ex_tgt_c != ex_q.pred_tgt));
  wire        np_ex_rd_link_c      = (ex_q.rd == 5'd1) || (ex_q.rd == 5'd5);
  wire        np_ex_rs1_link_c     = (ex_q.rs1 == 5'd1) || (ex_q.rs1 == 5'd5);
  wire        np_ex_is_call_c      = (ex_q.is_jal || ex_q.is_jalr) && np_ex_rd_link_c;
  wire        np_ex_is_ret_c       = ex_q.is_jalr && !np_ex_rd_link_c && np_ex_rs1_link_c && (ex_q.imm == 64'd0);
  wire        np_ex_fire_c         = in_npipe_i && ex_q.valid && !mem_redir_i && !np_ex_split_c && !np_stall_mem_i;

  // Registered EX -> BPU Resolution Update (fires in MEM aligned with mem_redir, cuts EX->BPU critical path!)
  always_ff @(posedge clk_i) begin : ff_bpu_upd
    if (rst_i) begin
      bpu_upd_o <= '0;
    end else begin
      bpu_upd_o.valid   <= np_ex_fire_c && np_ex_is_ctrl_c;
      bpu_upd_o.pc      <= ex_q.pc;
      bpu_upd_o.target  <= np_ex_tgt_c;
      bpu_upd_o.link_pc <= ex_q.next_pc;
      bpu_upd_o.taken   <= np_ex_actual_taken_c;
      bpu_upd_o.is_cond <= ex_q.is_branch;
      bpu_upd_o.is_call <= np_ex_is_call_c;
      bpu_upd_o.is_ret  <= np_ex_is_ret_c;
      bpu_upd_o.mispred <= np_ex_mispred_c;
      bpu_upd_o.ghr     <= ex_q.pred_ghr;
      bpu_upd_o.old_bht <= ex_q.pred_cnt;
    end
  end

  always_comb begin : comb_ex_to_mem
    ex_to_mem_o           = '0;
    ex_to_mem_o.valid     = ex_q.valid && !mem_redir_i && !np_ex_split_c;
    ex_to_mem_o.pc        = ex_q.pc;
    ex_to_mem_o.alu_res   = ex_q.writes_link ? ex_q.next_pc : shared_alu_res_w;
    ex_to_mem_o.agu_addr  = np_agu_addr_c;
    ex_to_mem_o.st_data   = np_sp_sh128_c[63:0];
    ex_to_mem_o.st_sel    = np_ex_m16_c[7:0];
    ex_to_mem_o.is_load   = (ex_q.mem_kind == mosaic_pkg::MEM_LOAD);
    ex_to_mem_o.is_store  = (ex_q.mem_kind == mosaic_pkg::MEM_STORE);
    ex_to_mem_o.mem_size  = ex_q.mem_size;
    ex_to_mem_o.mem_signed= ex_q.mem_signed;
    ex_to_mem_o.reg_write = ex_q.reg_write;
    ex_to_mem_o.rd        = ex_q.rd;
    ex_to_mem_o.redir     = np_ex_fire_c && np_ex_mispred_c;
    ex_to_mem_o.redir_tgt = np_ex_actual_next_c;
  end

  // =========================================================================
  // 5. Canonical Slow-Path Branch Target Calculator
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] btgt_link_w;
  /* verilator lint_on UNUSEDSIGNAL */

  (* syn_hier = "hard" *) mosaic_branch_target #(.XLEN(64)) u_br_tgt (
      .pc           (slow_dec_i.is_jalr ? slow_rs1_i : slow_pc_i),
      .insn_len     (slow_is_rvc_i ? 3'd2 : 3'd4),
      .imm          (slow_eff_imm_c),
      .is_branch    (slow_dec_i.is_branch),
      .is_jal       (slow_dec_i.is_jal),
      .is_jalr      (slow_dec_i.is_jalr),
      .branch_taken (br_taken_w),
      .link         (btgt_link_w),
      .target       (slow_btgt_target_o),
      .is_taken     (slow_btgt_taken_o)
  );

  // =========================================================================
  // 6. ONE Shared 16-DSP 3-Stage 64x64 Multiplier + Iterative Divider
  // =========================================================================
  mcu_muldiv_dsp #(.PIPE_MUL_EN(PIPE_MUL_EN)) u_muldiv (
      .clk_i       (clk_i),
      .rst_i       (rst_i),
      .req_valid_i (md_req_v_i),
      .req_ready_o (md_req_r_o),
      .req_op_i    (md_op_i),
      .req_w_i     (md_w_i),
      .req_a_i     (md_a_i),
      .req_b_i     (md_b_i),
      .res_valid_o (md_res_v_o),
      .res_ready_i (md_res_r_i),
      .res_data_o  (md_res_data_o)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ex_ok_w = &{1'b0, shared_alu_zero_w, btgt_link_w, slow_dec_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_ex_stage

`default_nettype wire
`endif // MCU_EX_STAGE_SV_
